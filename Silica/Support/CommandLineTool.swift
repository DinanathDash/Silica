import AppKit

/// The `silica` terminal command: a script in the app bundle (Resources/silica) that
/// hands its arguments to `open -a`, and the symlink on PATH that makes it a command.
enum CommandLineTool {
    static let name = "silica"

    /// Where Settings installs the command. On PATH for every shell through
    /// /etc/paths, but owned by root on most Macs.
    private static let installFolder = "/usr/local/bin"

    /// Where else a link to this copy may already be: Homebrew's cask puts it in
    /// its own bin.
    private static let knownFolders = [installFolder, "/opt/homebrew/bin"]

    private static var script: URL? {
        Bundle.main.url(forResource: name, withExtension: nil)
    }

    private static var linkPath: String { installFolder + "/" + name }

    /// The link on PATH that runs this copy's script, if there is one.
    static var installedPath: String? {
        guard let script else { return nil }
        let destination = script.resolvingSymlinksInPath().path(percentEncoded: false)
        return knownFolders
            .map { $0 + "/" + name }
            .first { path in
                (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
                    && URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false) == destination
            }
    }

    /// Why the command can't be installed from where the app is running, if it can't.
    /// Opened straight from the disk image or the Downloads folder, the app runs from
    /// a read-only volume (macOS moves a quarantined app to one), and a link to a
    /// path there breaks as soon as the app quits.
    static var unavailableReason: String? {
        guard script != nil else { return "This copy of Silica doesn’t include the command." }
        let volumeIsReadOnly = (try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        if volumeIsReadOnly || Bundle.main.bundlePath.contains("/AppTranslocation/") {
            return "Move Silica to the Applications folder first."
        }
        return nil
    }

    /// Links the command into /usr/local/bin, asking for an administrator's password
    /// where the folder isn't the user's to write to (as on most Macs).
    static func install() async {
        guard unavailableReason == nil, let script else { return }
        let fileManager = FileManager.default
        let target = script.path(percentEncoded: false)

        // A link is replaced (it's an older install, or another copy's); anything
        // else there isn't Silica's to overwrite.
        let existingIsLink = (try? fileManager.destinationOfSymbolicLink(atPath: linkPath)) != nil
        if !existingIsLink, fileManager.fileExists(atPath: linkPath) {
            let alert = NSAlert()
            alert.messageText = "There’s already a different “\(name)” in \(installFolder)."
            alert.informativeText = "Move or remove \(linkPath), then try again."
            alert.runModal()
            return
        }

        do {
            try fileManager.createDirectory(atPath: installFolder, withIntermediateDirectories: true)
            if existingIsLink { try fileManager.removeItem(atPath: linkPath) }
            try fileManager.createSymbolicLink(atPath: linkPath, withDestinationPath: target)
        } catch {
            switch await linkAsAdministrator(to: target) {
            case .linked, .cancelled: break
            case .failed: offerTerminalCommand(linking: target)
            }
        }
    }

    private enum AdministratorOutcome {
        case linked, cancelled, failed
    }

    /// Makes the link as root, behind the system's password prompt. AppleScript's
    /// `do shell script … with administrator privileges` is the supported way to ask
    /// for that without a privileged helper; `osascript` runs it so the wait for the
    /// password happens outside the app.
    private static func linkAsAdministrator(to target: String) async -> AdministratorOutcome {
        let command = "/bin/mkdir -p \(shellQuoted(installFolder)) && /bin/ln -sf \(shellQuoted(target)) \(shellQuoted(linkPath))"
        let prompt = "Silica wants to install the “\(name)” command in \(installFolder)."
        if Task.isCancelled { return .cancelled }

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        // The command and the prompt go in as arguments, so neither needs
        // escaping as AppleScript.
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
            "-e", "end run",
            command, prompt,
        ]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice

        let buffer = LockedDataBuffer()
        let state = AdminProcessState(process: process)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ioQueue = DispatchQueue(label: "com.hieudinh.Silica.clitool.io", qos: .utility)
                let pipeGroup = DispatchGroup()
                let errorHandle = errors.fileHandleForReading
                let fd = errorHandle.fileDescriptor
                if fd >= 0 {
                    let flags = fcntl(fd, F_GETFL)
                    if flags != -1 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                }
                pipeGroup.enter()
                let readSource = DispatchSource.makeReadSource(fileDescriptor: max(fd, 0), queue: ioQueue)
                var scratch = [UInt8](repeating: 0, count: 4096)
                var didClose = false

                readSource.setEventHandler {
                    guard fd >= 0, !didClose else { return }
                    while true {
                        let count = Darwin.read(fd, &scratch, scratch.count)
                        if count > 0 {
                            scratch.withUnsafeBytes { raw in
                                if let base = raw.baseAddress {
                                    buffer.append(bytes: base, count: count)
                                }
                            }
                        } else if count < 0 && errno == EINTR {
                            continue
                        } else if count < 0 && errno == EAGAIN {
                            break
                        } else {
                            readSource.cancel()
                            break
                        }
                    }
                }
                readSource.setCancelHandler {
                    if !didClose {
                        didClose = true
                        if fd >= 0 {
                            while true {
                                let count = Darwin.read(fd, &scratch, scratch.count)
                                if count > 0 {
                                    scratch.withUnsafeBytes { raw in
                                        if let base = raw.baseAddress {
                                            buffer.append(bytes: base, count: count)
                                        }
                                    }
                                } else if count < 0 && errno == EINTR {
                                    continue
                                } else {
                                    break
                                }
                            }
                        }
                        try? errorHandle.close()
                        pipeGroup.leave()
                    }
                }

                @Sendable func finish(_ outcome: AdministratorOutcome) {
                    guard state.markFinished() else { return }
                    readSource.cancel()
                    ioQueue.async {
                        continuation.resume(returning: outcome)
                    }
                }

                state.setCancelFallback {
                    finish(.cancelled)
                }

                process.terminationHandler = { proc in
                    let resolveOutcome: @Sendable () -> Void = {
                        let cancelled = state.didCancel
                        if proc.terminationStatus == 0 && !cancelled {
                            finish(.linked)
                            return
                        }
                        let message = buffer.takeUTF8String()
                        // -128 is AppleScript's "User canceled": the prompt was dismissed.
                        finish(message.contains("-128") || cancelled ? .cancelled : .failed)
                    }
                    let grace = DispatchWorkItem { resolveOutcome() }
                    ioQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: grace)
                    pipeGroup.notify(queue: ioQueue) {
                        grace.cancel()
                        resolveOutcome()
                    }
                }

                readSource.resume()

                guard state.shouldLaunch() else {
                    finish(.cancelled)
                    return
                }

                do {
                    try process.run()
                } catch {
                    finish(.failed)
                    return
                }

                if state.markLaunchedAndCheckCancelled() || Task.isCancelled {
                    state.cancelProcess()
                }
            }
        } onCancel: {
            state.cancelProcess()
        }
    }

    private nonisolated final class AdminProcessState: @unchecked Sendable {
        private let lock = NSLock()
        private weak var process: Process?
        private var didResume = false
        private var cancelled = false
        private var hasLaunched = false
        private var killWorkItem: DispatchWorkItem?
        private var fallbackWorkItem: DispatchWorkItem?
        private var cancelFallback: (@Sendable () -> Void)?

        init(process: Process) {
            self.process = process
        }

        var didCancel: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func setCancelFallback(_ fallback: @escaping @Sendable () -> Void) {
            lock.lock()
            if !didResume {
                cancelFallback = fallback
            }
            lock.unlock()
        }

        func shouldLaunch() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if Task.isCancelled { cancelled = true }
            return !didResume && !cancelled
        }

        func markLaunchedAndCheckCancelled() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            hasLaunched = true
            if Task.isCancelled { cancelled = true }
            return cancelled
        }

        func markFinished() -> Bool {
            lock.lock()
            guard !didResume else {
                lock.unlock()
                return false
            }
            didResume = true
            let killItem = killWorkItem
            let fallbackItem = fallbackWorkItem
            killWorkItem = nil
            fallbackWorkItem = nil
            cancelFallback = nil
            lock.unlock()
            killItem?.cancel()
            fallbackItem?.cancel()
            return true
        }

        func cancelProcess() {
            lock.lock()
            guard !didResume else {
                lock.unlock()
                return
            }
            cancelled = true
            guard hasLaunched, let proc = process else {
                lock.unlock()
                return
            }
            let pid = proc.processIdentifier
            if killWorkItem == nil && pid > 0 {
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let running = !self.didResume
                    self.lock.unlock()
                    if running { kill(pid, SIGKILL) }
                }
                killWorkItem = item
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: item)
            }
            if fallbackWorkItem == nil, let fallback = cancelFallback {
                let item = DispatchWorkItem {
                    fallback()
                }
                fallbackWorkItem = item
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5, execute: item)
            }
            let running = proc.isRunning
            lock.unlock()
            if running {
                proc.terminate()
            }
        }
    }

    private nonisolated final class LockedDataBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(bytes: UnsafeRawPointer, count: Int) {
            lock.lock()
            if data.count < 64_000 {
                let allowed = min(count, 64_000 - data.count)
                data.append(bytes.assumingMemoryBound(to: UInt8.self), count: allowed)
            }
            lock.unlock()
        }

        func takeUTF8String() -> String {
            lock.lock()
            defer {
                data = Data()
                lock.unlock()
            }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// For when the password prompt itself fails: the same thing, to run by hand.
    private static func offerTerminalCommand(linking target: String) {
        var command = "sudo ln -sf \(shellQuoted(target)) \(linkPath)"
        if !FileManager.default.fileExists(atPath: installFolder) {
            command = "sudo mkdir -p \(installFolder) && " + command
        }
        let alert = NSAlert()
        alert.messageText = "The command couldn’t be installed."
        alert.informativeText = "Run this in Terminal to install it:\n\n\(command)"
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    private static func shellQuoted(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
