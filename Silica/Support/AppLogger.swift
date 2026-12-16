import AppKit
import Darwin
import Foundation

private nonisolated(unsafe) var crashLogPathPointer: UnsafeMutablePointer<CChar>?

private nonisolated func writeSignalAscii(_ fd: Int32, _ pointer: UnsafePointer<UInt8>, _ length: Int) {
    var written = 0
    while written < length {
        let count = Darwin.write(fd, pointer + written, length - written)
        if count > 0 {
            written += count
        } else if count < 0 && errno == EINTR {
            continue
        } else {
            break
        }
    }
}

private nonisolated func writeSignalStaticString(_ fd: Int32, _ text: StaticString) {
    text.withUTF8Buffer { buffer in
        guard let base = buffer.baseAddress else { return }
        writeSignalAscii(fd, base, buffer.count)
    }
}

private nonisolated func writeSignalInt32(_ fd: Int32, _ value: Int32) {
    var buffer = [UInt8](repeating: 0, count: 16)
    var v = Int64(value)
    let isNegative = v < 0
    if isNegative { v = -v }
    var idx = buffer.count
    repeat {
        idx -= 1
        buffer[idx] = UInt8(48 + (v % 10))
        v /= 10
    } while v > 0
    if isNegative {
        idx -= 1
        buffer[idx] = 45
    }
    buffer.withUnsafeBufferPointer { ptr in
        guard let base = ptr.baseAddress else { return }
        writeSignalAscii(fd, base + idx, buffer.count - idx)
    }
}

nonisolated(unsafe) private let uncaughtExceptionHandler: (@convention(c) (NSException) -> Void) = { exception in
    let symbols = exception.callStackSymbols.joined(separator: "\n  ")
    let msg = "CRASH: Uncaught exception '\(exception.name.rawValue)': \(exception.reason ?? "Unknown reason")\nCall stack:\n  \(symbols)"
    AppLogger.emergencyLogSync(category: "CrashHandler", message: msg)
}

nonisolated(unsafe) private let fatalSignalHandler: (@convention(c) (Int32) -> Void) = { signum in
    // Only async-signal-safe POSIX calls are valid inside a signal handler.
    if let path = crashLogPathPointer {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            writeSignalStaticString(fd, "\n[CRASH] [SignalHandler] Received fatal signal ")
            writeSignalInt32(fd, signum)
            writeSignalStaticString(fd, "\n")
            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
            let frameCount = backtrace(&frames, Int32(frames.count))
            if frameCount > 0 {
                backtrace_symbols_fd(&frames, frameCount, fd)
            }
            Darwin.close(fd)
        }
    }
    Darwin.signal(signum, SIG_DFL)
    Darwin.raise(signum)
}

/// High-performance, memory-aware logging system with FIFO ordering, automatic log rotation,
/// maximum file size caps, and age-based purging.
nonisolated final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    enum Level: String, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
        case memory = "MEMORY"
    }

    private let maxFileSize: UInt64 = 5 * 1024 * 1024 // 5 MB per log file
    private let maxRotatedFiles = 5                  // Keep silica.log, silica.1.log ... silica.5.log (~30 MB max)
    private let maxAgeSeconds: TimeInterval = 7 * 86400 // 7 days auto-purge

    private let queue = DispatchQueue(label: "com.hieudinh.Silica.logger", qos: .utility)
    private let fileManager = FileManager.default
    private let logDirectory: URL
    private let currentLogFileURL: URL
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0

    private let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {
        let libraryURL = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(filePath: NSTemporaryDirectory())
        let logsDir = libraryURL.appending(path: "Logs/Silica", directoryHint: .isDirectory)
        self.logDirectory = logsDir
        let currentURL = logsDir.appending(path: "silica.log")
        self.currentLogFileURL = currentURL

        try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: currentURL.path(percentEncoded: false)) {
            fileManager.createFile(atPath: currentURL.path(percentEncoded: false), contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: currentURL)
        if let handle {
            _ = try? handle.seekToEnd()
            self.currentFileSize = (try? handle.offset()) ?? 0
        } else {
            self.currentFileSize = 0
        }
        self.fileHandle = handle
    }

    // MARK: - Public API (FIFO Serial Queue)

    static func debug(_ category: String, _ message: String) {
        let now = Date()
        shared.queue.async { shared.write(timestamp: now, level: .debug, category: category, message: message) }
    }

    static func info(_ category: String, _ message: String) {
        let now = Date()
        shared.queue.async { shared.write(timestamp: now, level: .info, category: category, message: message) }
    }

    static func warn(_ category: String, _ message: String) {
        let now = Date()
        shared.queue.async { shared.write(timestamp: now, level: .warn, category: category, message: message) }
    }

    static func error(_ category: String, _ message: String) {
        let now = Date()
        shared.queue.async { shared.write(timestamp: now, level: .error, category: category, message: message) }
    }

    static func memory(_ category: String, _ message: String) {
        let now = Date()
        let residentMB = currentResidentMemoryMB()
        let formatted = String(format: "%.1f MB | %@", residentMB, message)
        shared.queue.async { shared.write(timestamp: now, level: .memory, category: category, message: formatted) }
    }

    static var logFolderURL: URL {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(filePath: NSTemporaryDirectory())
        return libraryURL.appending(path: "Logs/Silica", directoryHint: .isDirectory)
    }

    @MainActor
    static func revealLogInFinder() {
        let folder = logFolderURL
        if !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let currentLog = folder.appending(path: "silica.log")
        if FileManager.default.fileExists(atPath: currentLog.path(percentEncoded: false)) {
            NSWorkspace.shared.activateFileViewerSelecting([currentLog])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    @MainActor
    static func exportLogs(to destinationURL: URL) throws {
        try shared.queue.sync {
            let folder = logFolderURL
            let currentLog = folder.appending(path: "silica.log")
            guard FileManager.default.fileExists(atPath: currentLog.path(percentEncoded: false)) else {
                FileManager.default.createFile(atPath: destinationURL.path(percentEncoded: false), contents: Data("No logs recorded.\n".utf8))
                return
            }
            if FileManager.default.fileExists(atPath: destinationURL.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.copyItem(at: currentLog, to: destinationURL)
        }
    }

    // MARK: - Crash & Exception Diagnostics

    static func installCrashAndExceptionHandlers() {
        let logDir = logFolderURL
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logPath = logDir.appending(path: "silica.log").path(percentEncoded: false)
        if crashLogPathPointer == nil {
            crashLogPathPointer = strdup(logPath)
        }

        NSSetUncaughtExceptionHandler(uncaughtExceptionHandler)
        let signals = [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE]
        for sig in signals {
            signal(sig, fatalSignalHandler)
        }
    }

    static func emergencyLogSync(category: String, message: String) {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())
        let line = "[\(timestamp)] [ERROR] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let logDir = logFolderURL
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let fileURL = logDir.appending(path: "silica.log")
        if !FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: fileURL.path(percentEncoded: false), contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }

    // MARK: - Memory Measurement

    static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024 * 1024)
    }

    // MARK: - Internal File Writing & Rotation

    private func write(timestamp: Date, level: Level, category: String, message: String) {
        let timestampText = dateFormatter.string(from: timestamp)
        let line = "[\(timestampText)] [\(level.rawValue)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        // Check if current file needs rotation
        if currentFileSize + UInt64(data.count) > maxFileSize {
            rotateLogs()
        }

        if let handle = fileHandle {
            try? handle.write(contentsOf: data)
            currentFileSize += UInt64(data.count)
        }
    }

    private func openCurrentLogFileSync() {
        if !fileManager.fileExists(atPath: currentLogFileURL.path(percentEncoded: false)) {
            fileManager.createFile(atPath: currentLogFileURL.path(percentEncoded: false), contents: nil)
        }
        fileHandle = try? FileHandle(forWritingTo: currentLogFileURL)
        if let handle = fileHandle {
            _ = try? handle.seekToEnd()
            currentFileSize = (try? handle.offset()) ?? 0
        }
    }

    private func rotateLogs() {
        try? fileHandle?.close()
        fileHandle = nil

        // Shift silica.N.log files: e.g. silica.4.log -> silica.5.log
        for i in (1..<maxRotatedFiles).reversed() {
            let src = logDirectory.appending(path: "silica.\(i).log")
            let dst = logDirectory.appending(path: "silica.\(i + 1).log")
            if fileManager.fileExists(atPath: src.path(percentEncoded: false)) {
                try? fileManager.removeItem(at: dst)
                try? fileManager.moveItem(at: src, to: dst)
            }
        }

        // silica.log -> silica.1.log
        let firstRotated = logDirectory.appending(path: "silica.1.log")
        try? fileManager.removeItem(at: firstRotated)
        try? fileManager.moveItem(at: currentLogFileURL, to: firstRotated)

        // Purge anything exceeding age limits
        purgeOldLogsSync()

        // Create fresh silica.log
        openCurrentLogFileSync()
    }

    private func purgeOldLogsSync() {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }

        let now = Date()
        for url in urls where url.pathExtension == "log" {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate,
               now.timeIntervalSince(modDate) > maxAgeSeconds {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}
