import Foundation
import Observation

/// Low-priority background directory and file size provider with caching.
/// Mimics asynchronous background calculation with concurrency limiting and time-based invalidation.
@MainActor @Observable
final class FileSizeCache {
    static let shared = FileSizeCache()

    private var cache: [URL: (size: Int64, date: Date)] = [:]
    private var shallowCountCache: [URL: (count: Int, date: Date)] = [:]
    private var inFlight: Set<URL> = []
    private var pendingQueue: [URL] = []
    private var activeTasks: [URL: Task<Void, Never>] = [:]
    private var activeScans = 0
    private var generation = 0
    private let maxConcurrentScans = 3
    private let cacheLifetime: TimeInterval = 300 // 5 minutes cache

    func formattedSize(for node: FileNode, isHoveredOrSelected: Bool) -> String? {
        guard isHoveredOrSelected else { return nil }

        if !node.isDirectory {
            if let cached = cache[node.url], Date().timeIntervalSince(cached.date) < cacheLifetime {
                return ByteCountFormatter.string(fromByteCount: cached.size, countStyle: .file)
            }
            if let values = try? node.url.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize {
                let size64 = Int64(size)
                let url = node.url
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pruneIfNeeded()
                    self.cache[url] = (size64, Date())
                }
                return ByteCountFormatter.string(fromByteCount: size64, countStyle: .file)
            }
            return nil
        }

        // For directories: return cached size if available
        if let cached = cache[node.url], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return ByteCountFormatter.string(fromByteCount: cached.size, countStyle: .file)
        }

        if !inFlight.contains(node.url) {
            let url = node.url
            Task { @MainActor [weak self] in
                self?.requestDirectorySize(for: url)
            }
        }

        if let shallow = shallowCountCache[node.url], Date().timeIntervalSince(shallow.date) < cacheLifetime {
            return "\(shallow.count) item\(shallow.count == 1 ? "" : "s")"
        }
        return nil
    }

    private func pruneIfNeeded() {
        let now = Date()
        if cache.count > 500 {
            cache = cache.filter { now.timeIntervalSince($0.value.date) < cacheLifetime }
            if cache.count > 1000 {
                let toKeep = cache.sorted { $0.value.date > $1.value.date }.prefix(500)
                cache = Dictionary(uniqueKeysWithValues: Array(toKeep))
            }
        }
        if shallowCountCache.count > 500 {
            shallowCountCache = shallowCountCache.filter { now.timeIntervalSince($0.value.date) < cacheLifetime }
            if shallowCountCache.count > 1000 {
                let toKeep = shallowCountCache.sorted { $0.value.date > $1.value.date }.prefix(500)
                shallowCountCache = Dictionary(uniqueKeysWithValues: Array(toKeep))
            }
        }
    }

    private func requestDirectorySize(for url: URL) {
        guard !inFlight.contains(url) else { return }
        if let cached = cache[url], Date().timeIntervalSince(cached.date) < cacheLifetime { return }
        inFlight.insert(url)
        pendingQueue.append(url)
        if pendingQueue.count > 64 {
            let dropped = pendingQueue.removeFirst()
            inFlight.remove(dropped)
        }
        drainPendingScans()
    }

    private func drainPendingScans() {
        while activeScans < maxConcurrentScans, !pendingQueue.isEmpty {
            let url = pendingQueue.removeFirst()
            let currentGeneration = generation
            activeScans += 1
            activeTasks[url] = Task.detached(priority: .utility) { [weak self] in
                let shallowCount = Task.isCancelled ? nil : (try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)))?.count
                let total = Task.isCancelled ? nil : DirectorySizeScanner.computeSize(at: url)
                await MainActor.run {
                    guard let self else { return }
                    self.activeTasks.removeValue(forKey: url)
                    self.activeScans = max(0, self.activeScans - 1)
                    self.inFlight.remove(url)
                    if !Task.isCancelled && self.generation == currentGeneration {
                        self.pruneIfNeeded()
                        if let shallowCount {
                            self.shallowCountCache[url] = (shallowCount, Date())
                        }
                        if let total {
                            self.cache[url] = (total, Date())
                        }
                    }
                    self.drainPendingScans()
                }
            }
        }
    }

    func invalidate(for url: URL) {
        cache.removeValue(forKey: url)
        shallowCountCache.removeValue(forKey: url)
    }

    func clear() {
        generation &+= 1
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        cache.removeAll()
        shallowCountCache.removeAll()
        inFlight.removeAll()
        pendingQueue.removeAll()
    }
}

nonisolated private enum DirectorySizeScanner {
    static func computeSize(at url: URL) -> Int64? {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        var total: Int64 = 0
        var itemsCount = 0

        for case let fileURL as URL in enumerator {
            if Task.isCancelled { return nil }
            itemsCount += 1
            // Prevent runaway processing in huge directories like node_modules
            if itemsCount > 2000 { break }

            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
               values.isDirectory != true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
