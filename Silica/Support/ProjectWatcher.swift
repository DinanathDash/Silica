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

    /// `onChange` runs on the main queue.
    init(url: URL, onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange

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
            [url.path(percentEncoded: false)] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        ) else {
            Unmanaged.passUnretained(self).release()
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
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
}
