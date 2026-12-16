import CoreServices
import Foundation

/// Reports changes anywhere under a project folder (FSEvents), batched over a
/// short delay so a `git checkout` or a build arrives as one callback.
nonisolated final class ProjectWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.hieudinh.Silica.fsevents", qos: .utility)
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var isStopped = false
    private let onChange: @MainActor @Sendable () -> Void
    /// Repository git directory when outside the project (linked worktree or subfolder project).
    private let outsideGitDirectory: String?

    /// `onChange` runs on the main queue.
    init(url: URL, onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange
        let root = url.path(percentEncoded: false)
        var watched = [root]
        let canonicalRoot = GitRepository.canonicalPath(root).trimmingTrailingSlash
        if let directory = GitRepository.locate(containing: url)?.gitDirectory,
           directory != canonicalRoot + "/.git",
           !directory.hasPrefix(canonicalRoot + "/") {
            watched.append(directory)
            outsideGitDirectory = directory
        } else {
            outsideGitDirectory = nil
        }

        var context = FSEventStreamContext(
            version: 0,
            // Released in `stop()` on `queue`, so the stream never outlives its watcher.
            info: Unmanaged.passRetained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ProjectWatcher>.fromOpaque(info).takeUnretainedValue()
            guard !watcher.stopped else { return }
            let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            watcher.handle(changed)
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context,
            watched as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        ) else {
            Unmanaged.passUnretained(self).release()
            return
        }
        let exclusions = ["node_modules", ".build", "DerivedData", "Pods", ".git/objects"]
            .map { canonicalRoot + "/" + $0 }
            .filter { FileManager.default.fileExists(atPath: $0) }
        if !exclusions.isEmpty {
            _ = FSEventStreamSetExclusionPaths(stream, exclusions as CFArray)
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        if !FSEventStreamStart(stream) {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            isStopped = true
            Unmanaged.passUnretained(self).release()
        }
    }

    private var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        let streamToClose = stream
        stream = nil
        lock.unlock()

        guard let streamToClose else { return }
        queue.async {
            FSEventStreamStop(streamToClose)
            FSEventStreamInvalidate(streamToClose)
            FSEventStreamRelease(streamToClose)
            Unmanaged.passUnretained(self).release()
        }
    }

    private func handle(_ paths: [String]) {
        guard !stopped else { return }
        // Trigger on working tree changes or git state mutations; ignore git object/log churn and build folders.
        let hasRelevantChange = paths.contains { path in
            if isInOutsideGitDirectory(path) {
                return changesOutsideGitStatus(path)
            }
            if path.contains("/.git/") || path.hasSuffix("/.git") {
                return path.hasSuffix("/.git")
                    || path.hasSuffix("/.git/")
                    || path.contains("/.git/index")
                    || path.contains("/.git/HEAD")
                    || path.contains("/.git/refs")
                    || path.contains("/.git/packed-refs")
            }
            if path.contains("/node_modules/")
                || path.contains("/.build/")
                || path.contains("/DerivedData/")
                || path.contains("/Pods/")
                || path.hasSuffix("/.DS_Store") {
                return false
            }
            return true
        }
        guard hasRelevantChange, !stopped else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            MainActor.assumeIsolated { self.onChange() }
        }
    }

    private func isInOutsideGitDirectory(_ path: String) -> Bool {
        guard let outsideGitDirectory else { return false }
        let trimmed = path.trimmingTrailingSlash
        return trimmed == outsideGitDirectory || trimmed.hasPrefix(outsideGitDirectory + "/")
    }

    private func changesOutsideGitStatus(_ path: String) -> Bool {
        guard let outsideGitDirectory else { return false }
        let trimmed = path.trimmingTrailingSlash
        if trimmed == outsideGitDirectory { return true }
        guard trimmed.hasPrefix(outsideGitDirectory + "/") else { return false }
        let suffix = trimmed.dropFirst(outsideGitDirectory.count)
        return suffix.hasPrefix("/index")
            || suffix.hasPrefix("/HEAD")
            || suffix.hasPrefix("/refs")
            || suffix.hasPrefix("/packed-refs")
    }
}
