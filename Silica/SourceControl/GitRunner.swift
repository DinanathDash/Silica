import Foundation

/// Git and GitHub CLI process runner with per-repository mutation serialization,
/// concurrent read-only queries, timeout enforcement, and cooperative cancellation.
actor GitRunner {
    static let shared = GitRunner()

    private let gitExecutable = "/usr/bin/git"
    private var activeMutations: Set<String> = []
    private var mutationWaiters: [String: [MutationWaiter]] = [:]

    private static let defaultGitTimeout: TimeInterval = 30
    private static let networkGitTimeout: TimeInterval = 120
    private static let cloneTimeout: TimeInterval = 300
    private static let ghTimeout: TimeInterval = 60

    struct Result: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var isSuccess: Bool { exitCode == 0 }
    }

    /// Runs a git command in `directory`.
    /// Mutating commands are serialized per repository; read-only queries execute concurrently.
    func run(arguments: [String], in directory: URL, timeout: TimeInterval? = nil) async -> Result {
        if Task.isCancelled {
            return Result(exitCode: -1, stdout: "", stderr: "Operation cancelled.")
        }

        let resolvedTimeout = timeout ?? Self.recommendedTimeout(for: arguments)
        let repoKey = GitRepository.canonicalPath(directory.path(percentEncoded: false)).trimmingTrailingSlash
        let executable = gitExecutable
        let fullArgs = ["-C", directory.path(percentEncoded: false)] + arguments
        let commandStr = "git " + arguments.joined(separator: " ")

        guard Self.isMutatingCommand(arguments) else {
            return await Self.executeProcess(
                executableURL: URL(filePath: executable),
                arguments: fullArgs,
                currentDirectoryURL: nil,
                extraEnvironment: [:],
                timeout: resolvedTimeout,
                logLabel: commandStr
            )
        }

        guard await acquireMutationSlot(for: repoKey) else {
            return Result(exitCode: -1, stdout: "", stderr: "Operation cancelled.")
        }
        defer { releaseMutationSlot(for: repoKey) }

        if Task.isCancelled {
            return Result(exitCode: -1, stdout: "", stderr: "Operation cancelled.")
        }

        return await Self.executeProcess(
            executableURL: URL(filePath: executable),
            arguments: fullArgs,
            currentDirectoryURL: nil,
            extraEnvironment: [:],
            timeout: resolvedTimeout,
            logLabel: commandStr
        )
    }

    private func acquireMutationSlot(for repoKey: String) async -> Bool {
        if Task.isCancelled { return false }
        if !activeMutations.contains(repoKey) {
            activeMutations.insert(repoKey)
            return true
        }

        let waiter = MutationWaiter()
        mutationWaiters[repoKey, default: []].append(waiter)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.setContinuation(continuation)
            }
        } onCancel: {
            waiter.cancel()
            Task { await self.pruneCancelledWaiters(for: repoKey) }
        }
    }

    private func pruneCancelledWaiters(for repoKey: String) {
        guard var waiters = mutationWaiters[repoKey] else { return }
        waiters.removeAll { $0.isCancelled }
        if waiters.isEmpty {
            mutationWaiters.removeValue(forKey: repoKey)
        } else {
            mutationWaiters[repoKey] = waiters
        }
    }

    private func releaseMutationSlot(for repoKey: String) {
        guard var waiters = mutationWaiters[repoKey], !waiters.isEmpty else {
            activeMutations.remove(repoKey)
            return
        }
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            if next.grantSlot() {
                if waiters.isEmpty {
                    mutationWaiters.removeValue(forKey: repoKey)
                } else {
                    mutationWaiters[repoKey] = waiters
                }
                return
            }
        }
        mutationWaiters.removeValue(forKey: repoKey)
        activeMutations.remove(repoKey)
    }

    /// Clones a repository on its own process without blocking workspace git operations.
    nonisolated func clone(url: String, to destination: URL, environment extraEnv: [String: String] = [:]) async -> Result {
        let parent = destination.deletingLastPathComponent()
        return await Self.executeProcess(
            executableURL: URL(filePath: "/usr/bin/git"),
            arguments: ["clone", "--", url, destination.path(percentEncoded: false)],
            currentDirectoryURL: parent,
            extraEnvironment: extraEnv,
            timeout: Self.cloneTimeout,
            logLabel: "git clone \(url)"
        )
    }

    /// Runs a GitHub CLI (`gh`) command on its own process.
    nonisolated func runGH(arguments: [String], in directory: URL, timeout: TimeInterval? = nil) async -> Result {
        let ghPaths = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ]
        let foundPath = ghPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
        let executableURL: URL
        let resolvedArgs: [String]
        if let foundPath {
            executableURL = URL(filePath: foundPath)
            resolvedArgs = arguments
        } else {
            executableURL = URL(filePath: "/usr/bin/env")
            resolvedArgs = ["gh"] + arguments
        }

        return await Self.executeProcess(
            executableURL: executableURL,
            arguments: resolvedArgs,
            currentDirectoryURL: directory,
            extraEnvironment: [:],
            timeout: timeout ?? Self.ghTimeout,
            logLabel: "gh " + arguments.joined(separator: " ")
        )
    }

    // MARK: - Classification

    nonisolated private static func recommendedTimeout(for arguments: [String]) -> TimeInterval {
        guard let subcommand = extractSubcommand(from: arguments) else {
            return defaultGitTimeout
        }
        switch subcommand {
        case "fetch", "pull", "push", "ls-remote", "clone":
            return networkGitTimeout
        default:
            return defaultGitTimeout
        }
    }

    nonisolated private static func isMutatingCommand(_ arguments: [String]) -> Bool {
        guard let subcommand = extractSubcommand(from: arguments) else { return false }
        switch subcommand {
        case "add", "restore", "clean", "commit", "checkout", "switch",
             "merge", "rebase", "cherry-pick", "reset", "revert", "init",
             "fetch", "pull", "push":
            return true
        case "stash":
            if let idx = arguments.firstIndex(of: "stash"), idx + 1 < arguments.count {
                let action = arguments[idx + 1]
                return action != "list" && action != "show"
            }
            return true
        case "branch":
            let mutatingFlags: Set<String> = [
                "-d", "-D", "-m", "-M", "-c", "-C",
                "--delete", "--move", "--copy", "--set-upstream-to", "--unset-upstream"
            ]
            return arguments.contains { mutatingFlags.contains($0) }
        case "remote":
            if let idx = arguments.firstIndex(of: "remote"), idx + 1 < arguments.count {
                let action = arguments[idx + 1]
                return ["add", "remove", "rm", "rename", "set-url", "prune"].contains(action)
            }
            return false
        case "tag":
            return arguments.contains { $0 == "-d" || $0 == "--delete" || $0 == "-a" || $0 == "-f" }
        default:
            return false
        }
    }

    nonisolated private static func extractSubcommand(from arguments: [String]) -> String? {
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "-c" || arg == "-C" {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            return arg
        }
        return nil
    }

    // MARK: - Process Execution

    nonisolated private static func executeProcess(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        extraEnvironment: [String: String],
        timeout: TimeInterval,
        logLabel: String
    ) async -> Result {
        if Task.isCancelled {
            return Result(exitCode: -1, stdout: "", stderr: "Operation cancelled.")
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }

        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        if environment["GIT_SSH_COMMAND"] == nil {
            environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        }
        for (k, v) in extraEnvironment { environment[k] = v }
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let startTime = CFAbsoluteTimeGetCurrent()
        AppLogger.debug("Git", "Exec: \(logLabel)")

        let state = ProcessExecutionState(process: process)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ioQueue = DispatchQueue(label: "com.hieudinh.Silica.git.io", qos: .utility)
                let pipeGroup = DispatchGroup()
                let stdoutBuf = OutputBuffer()
                let stderrBuf = OutputBuffer()
                let stdoutHandle = stdoutPipe.fileHandleForReading
                let stderrHandle = stderrPipe.fileHandleForReading
                let stdoutSource = makePipeReadSource(handle: stdoutHandle, queue: ioQueue, group: pipeGroup, buffer: stdoutBuf)
                let stderrSource = makePipeReadSource(handle: stderrHandle, queue: ioQueue, group: pipeGroup, buffer: stderrBuf)

                let finishIfNeeded: @Sendable (Int32, String?) -> Void = { exitCode, overrideError in
                    guard state.markFinished() else { return }
                    state.cancelTimers()

                    stdoutSource.cancel()
                    stderrSource.cancel()

                    // Wait for cancel handlers on `ioQueue` to flush/close descriptors before reading buffers.
                    ioQueue.async {
                        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                        let outStr = stdoutBuf.takeString()
                        var errStr = stderrBuf.takeString()
                        if let overrideError, errStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            errStr = overrideError
                        }

                        if exitCode == 0 {
                            AppLogger.debug("Git", "Done [\(elapsedMs)ms]: \(logLabel)")
                        } else {
                            AppLogger.warn("Git", "Failed [\(elapsedMs)ms, exit \(exitCode)]: \(logLabel) | Err: \(errStr.prefix(200))")
                        }

                        continuation.resume(returning: Result(
                            exitCode: exitCode,
                            stdout: outStr,
                            stderr: errStr
                        ))
                    }
                }

                process.terminationHandler = { proc in
                    let overrideErr: String?
                    if state.didTimeOut {
                        overrideErr = "Operation timed out after \(Int(timeout))s."
                    } else if state.didCancel {
                        overrideErr = "Operation cancelled."
                    } else {
                        overrideErr = nil
                    }
                    let code: Int32 = (state.didTimeOut || state.didCancel) && proc.terminationStatus == 0 ? -1 : proc.terminationStatus

                    let complete = {
                        finishIfNeeded(code, overrideErr)
                    }
                    // Allow short window for pipe EOF; orphaned grandchildren must not hang completion.
                    let deadline = DispatchTime.now() + .milliseconds(100)
                    let drainGrace = DispatchWorkItem { complete() }
                    ioQueue.asyncAfter(deadline: deadline, execute: drainGrace)
                    pipeGroup.notify(queue: ioQueue) {
                        drainGrace.cancel()
                        complete()
                    }
                }

                state.setCancelFallback {
                    finishIfNeeded(-1, "Operation cancelled.")
                }

                stdoutSource.resume()
                stderrSource.resume()

                guard state.shouldLaunch() else {
                    finishIfNeeded(-1, "Operation cancelled.")
                    return
                }

                do {
                    try process.run()
                } catch {
                    AppLogger.error("Git", "Launch error: \(error.localizedDescription) for \(logLabel)")
                    finishIfNeeded(-1, error.localizedDescription)
                    return
                }

                state.armTimeout(seconds: timeout) {
                    finishIfNeeded(-1, "Operation timed out after \(Int(timeout))s.")
                }

                if state.markLaunchedAndCheckCancelled() || Task.isCancelled {
                    state.cancelProcess()
                }
            }
        } onCancel: {
            state.cancelProcess()
        }
    }

    nonisolated private static func makePipeReadSource(
        handle: FileHandle,
        queue: DispatchQueue,
        group: DispatchGroup,
        buffer: OutputBuffer
    ) -> DispatchSourceRead {
        let fd = handle.fileDescriptor
        if fd >= 0 {
            let flags = fcntl(fd, F_GETFL)
            if flags != -1 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }
        group.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: max(fd, 0), queue: queue)
        var scratch = [UInt8](repeating: 0, count: 16_384)
        var didClose = false

        source.setEventHandler {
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
                    source.cancel()
                    break
                }
            }
        }
        source.setCancelHandler {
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
                try? handle.close()
                group.leave()
            }
        }
        return source
    }
}

private nonisolated final class MutationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var resolved = false
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func setContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if resolved {
            lock.unlock()
            continuation.resume(returning: !cancelled)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func grantSlot() -> Bool {
        lock.lock()
        guard !cancelled, !resolved else {
            lock.unlock()
            return false
        }
        resolved = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: true)
        return true
    }

    func cancel() {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        cancelled = true
        resolved = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: false)
    }
}

private nonisolated final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private weak var process: Process?
    private var finished = false
    private var timedOut = false
    private var cancelled = false
    private var hasLaunched = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var killWorkItem: DispatchWorkItem?
    private var fallbackWorkItem: DispatchWorkItem?
    private var cancelFallback: (@Sendable () -> Void)?

    init(process: Process) {
        self.process = process
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    var didCancel: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func shouldLaunch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if Task.isCancelled { cancelled = true }
        return !finished && !cancelled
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
        defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        cancelFallback = nil
        return true
    }

    func cancelTimers() {
        lock.lock()
        let t = timeoutWorkItem
        let k = killWorkItem
        let f = fallbackWorkItem
        timeoutWorkItem = nil
        killWorkItem = nil
        fallbackWorkItem = nil
        cancelFallback = nil
        lock.unlock()
        t?.cancel()
        k?.cancel()
        f?.cancel()
    }

    func setCancelFallback(_ fallback: @escaping @Sendable () -> Void) {
        lock.lock()
        let alreadyCancelled = cancelled && !finished && hasLaunched
        if !finished {
            cancelFallback = fallback
        }
        lock.unlock()
        if alreadyCancelled {
            scheduleFallback(fallback)
        }
    }

    func armTimeout(seconds: TimeInterval, fallbackFinish: @escaping @Sendable () -> Void) {
        guard seconds > 0 else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.triggerTermination(reasonIsTimeout: true, fallbackFinish: fallbackFinish)
        }
        lock.lock()
        guard !finished else { lock.unlock(); return }
        timeoutWorkItem = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancelProcess() {
        lock.lock()
        let fallback = cancelFallback
        lock.unlock()
        triggerTermination(reasonIsTimeout: false, fallbackFinish: fallback)
    }

    private func scheduleFallback(_ fallback: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !finished, fallbackWorkItem == nil else {
            lock.unlock()
            return
        }
        let item = DispatchWorkItem {
            fallback()
        }
        fallbackWorkItem = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func triggerTermination(reasonIsTimeout: Bool, fallbackFinish: (@Sendable () -> Void)?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        if reasonIsTimeout {
            timedOut = true
        } else {
            cancelled = true
        }
        guard hasLaunched else {
            lock.unlock()
            return
        }
        let proc = process
        let pid = proc?.processIdentifier ?? 0
        // Capture child processes (e.g. ssh, git-remote-https) before parent terminates and reparents them.
        let descendants = pid > 0 ? Self.collectDescendants(of: pid) : []
        if killWorkItem == nil && pid > 0 {
            let killItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillRunning = !self.finished
                self.lock.unlock()
                guard stillRunning else { return }
                for childPid in descendants {
                    kill(childPid, SIGKILL)
                }
                kill(pid, SIGKILL)
            }
            killWorkItem = killItem
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: killItem)
        }
        let resolvedFallback = fallbackFinish ?? cancelFallback
        if let resolvedFallback, fallbackWorkItem == nil {
            let fallback = DispatchWorkItem {
                resolvedFallback()
            }
            fallbackWorkItem = fallback
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5, execute: fallback)
        }
        lock.unlock()

        for childPid in descendants {
            kill(childPid, SIGTERM)
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private static func collectDescendants(of rootPid: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var seen: Set<pid_t> = [rootPid]
        var queue: [pid_t] = [rootPid]
        var index = 0
        let maxProcesses = 128

        while index < queue.count && result.count < maxProcesses {
            let parent = queue[index]
            index += 1
            let byteSize = proc_listchildpids(parent, nil, 0)
            guard byteSize > 0 else { continue }
            let capacity = Int(byteSize) / MemoryLayout<pid_t>.size
            var children = [pid_t](repeating: 0, count: capacity)
            let actualBytes = children.withUnsafeMutableBytes { buf in
                proc_listchildpids(parent, buf.baseAddress, Int32(buf.count))
            }
            let count = min(capacity, Int(actualBytes) / MemoryLayout<pid_t>.size)
            for child in children.prefix(count) where child > 0 && !seen.contains(child) {
                seen.insert(child)
                result.append(child)
                queue.append(child)
                if result.count >= maxProcesses { break }
            }
        }
        return result
    }
}

/// Thread-safe buffer for capturing standard process pipe output without mutation warnings.
private nonisolated final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maxBytes = 15 * 1024 * 1024 // 15MB cap to avoid runaway allocations

    func append(bytes: UnsafeRawPointer, count: Int) {
        lock.lock()
        if data.count < maxBytes {
            let allowed = min(count, maxBytes - data.count)
            data.append(bytes.assumingMemoryBound(to: UInt8.self), count: allowed)
        }
        lock.unlock()
    }

    func takeString() -> String {
        lock.lock()
        defer {
            data = Data()
            lock.unlock()
        }
        return String(decoding: data, as: UTF8.self)
    }
}
