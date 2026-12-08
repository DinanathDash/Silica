import Foundation

/// Git and GitHub CLI process runner with per-repository mutation serialization,
/// concurrent read-only queries, timeout enforcement, and cooperative cancellation.
actor GitRunner {
    static let shared = GitRunner()

    private let gitExecutable = "/usr/bin/git"
    private var mutationTails: [String: Task<Void, Never>] = [:]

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
        let repoKey = directory.standardizedFileURL.path(percentEncoded: false)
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

        let previousTail = mutationTails[repoKey]
        let operationTask = Task<Result, Never> {
            _ = await previousTail?.value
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
        let tailTask = Task<Void, Never> {
            _ = await operationTask.value
        }
        mutationTails[repoKey] = tailTask

        defer {
            // Clear tail reference once no newer task replaced it so closed repos leave no entries.
            if mutationTails[repoKey] == tailTask {
                mutationTails.removeValue(forKey: repoKey)
            }
        }

        return await withTaskCancellationHandler {
            await operationTask.value
        } onCancel: {
            operationTask.cancel()
        }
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
                let stdoutBuf = OutputBuffer()
                let stderrBuf = OutputBuffer()

                let finishIfNeeded: @Sendable (Int32, String?) -> Void = { exitCode, overrideError in
                    guard state.markFinished() else { return }
                    state.cancelTimers()

                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil

                    drainNonBlocking(handle: stdoutPipe.fileHandleForReading, into: stdoutBuf)
                    drainNonBlocking(handle: stderrPipe.fileHandleForReading, into: stderrBuf)

                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()

                    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    let outStr = stdoutBuf.string()
                    var errStr = stderrBuf.string()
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

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if !chunk.isEmpty { stdoutBuf.append(chunk) }
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if !chunk.isEmpty { stderrBuf.append(chunk) }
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
                    finishIfNeeded(code, overrideErr)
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
                state.setCancelFallback {
                    finishIfNeeded(-1, "Operation cancelled.")
                }

                if Task.isCancelled {
                    state.cancelProcess()
                }
            }
        } onCancel: {
            state.cancelProcess()
        }
    }

    nonisolated private static func drainNonBlocking(handle: FileHandle, into buffer: OutputBuffer) {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return }
        let currentFlags = fcntl(fd, F_GETFL)
        if currentFlags != -1 {
            _ = fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)
        }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(Data(chunk.prefix(count)))
            } else {
                break
            }
        }
    }
}

private nonisolated final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private weak var process: Process?
    private var finished = false
    private var timedOut = false
    private var cancelled = false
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
        let alreadyCancelled = cancelled && !finished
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
        let proc = process
        let pid = proc?.processIdentifier ?? 0
        if killWorkItem == nil && pid > 0 {
            let killItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillRunning = !self.finished
                self.lock.unlock()
                if stillRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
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

        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

/// Thread-safe buffer for capturing standard process pipe output without mutation warnings.
private nonisolated final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maxBytes = 15 * 1024 * 1024 // 15MB cap to avoid runaway allocations

    func append(_ chunk: Data) {
        lock.lock()
        if data.count < maxBytes {
            let allowed = min(chunk.count, maxBytes - data.count)
            data.append(chunk.prefix(allowed))
        }
        lock.unlock()
    }

    func string() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
