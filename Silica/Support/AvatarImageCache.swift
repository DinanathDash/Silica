import AppKit
import CryptoKit
import ImageIO
import SwiftUI

/// App-wide avatar caching and compression service.
/// Compresses avatars to crisp 96x96 thumbnails and strictly caps persistent disk cache under 20MB.
@MainActor
final class AvatarImageCache {
    static let shared = AvatarImageCache()

    private let memoryCache = NSCache<NSString, NSImage>()
    private var inFlight: [String: (task: Task<NSImage?, Never>, waiters: Int)] = [:]
    nonisolated private let diskCacheURL: URL
    private let maxDiskBytes: Int64 = 20 * 1024 * 1024 // 20 MB maximum disk cache
    private let maxDownloadBytes = 5 * 1024 * 1024 // 5 MB max avatar download
    private let maxPixelDimension: CGFloat = 96
    nonisolated private let pruneLock = NSLock()
    nonisolated(unsafe) private var lastPruneTime: CFAbsoluteTime = 0

    nonisolated private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private init() {
        memoryCache.countLimit = 250
        memoryCache.totalCostLimit = 15 * 1024 * 1024

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskCacheURL = caches.appendingPathComponent("com.silica.avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheURL, withIntermediateDirectories: true)
    }

    /// Fast synchronous memory-only hit on MainActor to avoid disk stalling
    func cachedImage(for url: URL) -> NSImage? {
        let key = url.absoluteString as NSString
        return memoryCache.object(forKey: key)
    }

    /// Asynchronously returns the cached image (memory or disk), or downloads, compresses, and caches to disk.
    func image(for url: URL) async -> NSImage? {
        let key = url.absoluteString as NSString
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }

        let urlString = url.absoluteString
        let task: Task<NSImage?, Never>
        if var ongoing = inFlight[urlString] {
            ongoing.waiters += 1
            inFlight[urlString] = ongoing
            task = ongoing.task
        } else {
            let newTask = Task<NSImage?, Never>.detached(priority: .userInitiated) { [weak self] in
                guard let self, !Task.isCancelled else { return nil }
                let path = self.fileURL(for: url)
                if let data = try? Data(contentsOf: path), let img = NSImage(data: data) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
                    return img
                }

                var request = URLRequest(url: url)
                request.timeoutInterval = 4
                guard !Task.isCancelled,
                      let (data, response) = try? await Self.session.data(for: request),
                      !Task.isCancelled,
                      data.count <= self.maxDownloadBytes,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let processed = self.downscaleAndEncode(data: data) else {
                    return nil
                }

                try? processed.jpegData.write(to: path, options: .atomic)
                self.schedulePruneIfNeeded()
                return processed.image
            }
            inFlight[urlString] = (newTask, 1)
            task = newTask
        }

        let claimRelease = OneShotClaim()
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            if claimRelease.claim() {
                Task { @MainActor [weak self] in
                    self?.releaseWaiter(for: urlString, task: task)
                }
            }
        }
        if claimRelease.claim() {
            releaseWaiter(for: urlString, task: task)
        }

        if let result {
            let cost = Int(result.size.width * result.size.height * 4)
            memoryCache.setObject(result, forKey: key, cost: cost)
        }
        return result
    }

    private func releaseWaiter(for key: String, task: Task<NSImage?, Never>) {
        guard var entry = inFlight[key], entry.task == task else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            inFlight.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlight[key] = entry
        }
    }

    private nonisolated final class OneShotClaim: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    /// Fast synchronous memory-only hit for author avatar
    func cachedAuthorAvatar(email: String, name: String, remoteHost: RemoteHostType = .unknown) -> NSImage? {
        let key = authorKey(email: email, name: name, host: remoteHost) as NSString
        return memoryCache.object(forKey: key)
    }

    private func authorKey(email: String, name: String, host: RemoteHostType = .unknown) -> String {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let id = cleanEmail.isEmpty ? cleanName : cleanEmail
        return "\(host.rawValue):\(id)"
    }

    /// Resolves author avatar from repository host platform (GitLab, GitHub, Bitbucket, Gravatar, etc.)
    func resolveAuthorAvatar(
        authorName: String,
        authorEmail: String,
        remoteHost: RemoteHostType,
        remoteOriginURL: String?
    ) async -> NSImage? {
        let key = authorKey(email: authorEmail, name: authorName, host: remoteHost)
        guard !key.isEmpty else { return nil }

        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }

        let task: Task<NSImage?, Never>
        if var ongoing = inFlight[key] {
            ongoing.waiters += 1
            inFlight[key] = ongoing
            task = ongoing.task
        } else {
            let newTask = Task<NSImage?, Never>.detached(priority: .userInitiated) { [weak self] in
                guard let self, !Task.isCancelled else { return nil }
                let path = self.fileURL(for: key)
                if let data = try? Data(contentsOf: path), let img = NSImage(data: data) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
                    return img
                }

                let candidates = await self.candidateAvatarURLs(
                    name: authorName,
                    email: authorEmail,
                    remoteHost: remoteHost,
                    remoteOriginURL: remoteOriginURL
                )

                for url in candidates {
                    if Task.isCancelled { return nil }
                    if let data = await self.fetchImageData(from: url),
                       let processed = self.downscaleAndEncode(data: data) {
                        try? processed.jpegData.write(to: path, options: .atomic)
                        self.schedulePruneIfNeeded()
                        return processed.image
                    }
                }

                return nil
            }
            inFlight[key] = (newTask, 1)
            task = newTask
        }

        let claimRelease = OneShotClaim()
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            if claimRelease.claim() {
                Task { @MainActor [weak self] in
                    self?.releaseWaiter(for: key, task: task)
                }
            }
        }
        if claimRelease.claim() {
            releaseWaiter(for: key, task: task)
        }

        if let result {
            let cost = Int(result.size.width * result.size.height * 4)
            memoryCache.setObject(result, forKey: key as NSString, cost: cost)
        }
        return result
    }

    nonisolated private func parseHost(from remoteOrigin: String?) -> String? {
        guard let remote = remoteOrigin?.trimmingCharacters(in: .whitespacesAndNewlines), !remote.isEmpty else { return nil }
        if let atIdx = remote.firstIndex(of: "@"), let colonIdx = remote.firstIndex(of: ":"), atIdx < colonIdx {
            let hostPart = String(remote[remote.index(after: atIdx)..<colonIdx])
            if !hostPart.isEmpty { return hostPart.lowercased() }
        }
        if let url = URL(string: remote), let host = url.host {
            return host.lowercased()
        }
        return nil
    }

    nonisolated private func candidateAvatarURLs(
        name: String,
        email: String,
        remoteHost: RemoteHostType,
        remoteOriginURL: String?
    ) async -> [URL] {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedHost = parseHost(from: remoteOriginURL)
        let host = parsedHost ?? (remoteHost == .gitlab ? "gitlab.com" : (remoteHost == .github ? "github.com" : nil))

        var candidates: [URL] = []

        let isGitLab = remoteHost == .gitlab || (host?.contains("gitlab") ?? false)
        let isGitHub = remoteHost == .github || (host?.contains("github") ?? false)
        let isBitbucket = (host?.contains("bitbucket") ?? false)

        if isGitLab {
            let gitlabHost = host ?? "gitlab.com"
            var glUsername: String?
            if cleanEmail.contains("noreply.gitlab.com") || cleanEmail.contains("gitlab") {
                let local = cleanEmail.components(separatedBy: "@").first ?? ""
                let parts = local.components(separatedBy: "-")
                glUsername = parts.count > 1 ? parts.last : local
            } else if !cleanName.isEmpty && !cleanName.contains(" ") {
                glUsername = cleanName
            }

            if !Task.isCancelled,
               let username = glUsername, !username.isEmpty,
               let apiURL = URL(string: "https://\(gitlabHost)/api/v4/users?username=\(username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username)") {
                if let avatar = await fetchGitLabAvatarFromJSON(apiURL: apiURL) {
                    candidates.append(avatar)
                }
            }

            if !Task.isCancelled,
               !cleanEmail.isEmpty,
               let apiURL = URL(string: "https://\(gitlabHost)/api/v4/avatar?email=\(cleanEmail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanEmail)&size=96") {
                if let avatar = await fetchGitLabAvatarFromJSON(apiURL: apiURL) {
                    candidates.append(avatar)
                }
            }

            if !cleanEmail.isEmpty {
                if let url = URL(string: "https://secure.gravatar.com/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
                if let url = URL(string: "https://seccdn.libravatar.org/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
            }
        } else if isGitHub {
            if cleanEmail.contains("noreply.github.com") {
                let local = cleanEmail.components(separatedBy: "@").first ?? ""
                let username = local.components(separatedBy: "+").last ?? local
                if !username.isEmpty, let url = URL(string: "https://github.com/\(username).png?size=96") {
                    candidates.append(url)
                }
            }
            if !cleanName.isEmpty && !cleanName.contains(" "),
               let url = URL(string: "https://github.com/\(cleanName).png?size=96") {
                candidates.append(url)
            }
            if !cleanEmail.isEmpty {
                if let url = URL(string: "https://www.gravatar.com/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
                if let url = URL(string: "https://seccdn.libravatar.org/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
            }
        } else if isBitbucket {
            if !cleanName.isEmpty && !cleanName.contains(" "),
               let url = URL(string: "https://bitbucket.org/account/\(cleanName)/avatar/96/") {
                candidates.append(url)
            }
            if !cleanEmail.isEmpty {
                if let url = URL(string: "https://www.gravatar.com/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
            }
        } else {
            // Self-hosted, Codeberg, Gitea, or generic git repo
            if let host, !host.isEmpty, !cleanEmail.isEmpty {
                if let url = URL(string: "https://\(host)/avatar/\(cleanEmail.md5Hash)?size=96") {
                    candidates.append(url)
                }
            }
            if !cleanEmail.isEmpty {
                if let url = URL(string: "https://www.gravatar.com/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
                if let url = URL(string: "https://seccdn.libravatar.org/avatar/\(cleanEmail.md5Hash)?s=96&d=404") {
                    candidates.append(url)
                }
            }
            if !cleanName.isEmpty && !cleanName.contains(" ") && cleanEmail.contains("github"),
               let url = URL(string: "https://github.com/\(cleanName).png?size=96") {
                candidates.append(url)
            }
        }

        return candidates
    }

    nonisolated private func fetchGitLabAvatarFromJSON(apiURL: URL) async -> URL? {
        var req = URLRequest(url: apiURL)
        req.timeoutInterval = 3
        guard let (data, resp) = try? await Self.session.data(for: req),
              data.count <= 1_048_576,
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        if let jsonDict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let avatarStr = jsonDict["avatar_url"] as? String,
           let url = URL(string: avatarStr) {
            return url
        }
        if let jsonArr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let first = jsonArr.first,
           let avatarStr = first["avatar_url"] as? String,
           let url = URL(string: avatarStr) {
            return url
        }
        return nil
    }

    nonisolated private func fetchImageData(from url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        guard let (data, resp) = try? await Self.session.data(for: req),
              data.count <= maxDownloadBytes,
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let mime = http.mimeType?.lowercased(),
              mime.hasPrefix("image/") else {
            return nil
        }
        return data
    }

    nonisolated private func fileURL(for url: URL) -> URL {
        fileURL(for: url.absoluteString)
    }

    nonisolated private func fileURL(for key: String) -> URL {
        let hash = Insecure.MD5.hash(data: Data(key.utf8)).map { String(format: "%02hhx", $0) }.joined()
        return diskCacheURL.appendingPathComponent("\(hash).jpg")
    }

    nonisolated private func downscaleAndEncode(data: Data) -> (image: NSImage, jpegData: Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
        ]
        guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: thumbCG, size: NSSize(width: CGFloat(thumbCG.width), height: CGFloat(thumbCG.height)))
        let rep = NSBitmapImageRep(cgImage: thumbCG)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            return nil
        }
        return (image, jpegData)
    }

    nonisolated private func schedulePruneIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        pruneLock.lock()
        guard now - lastPruneTime >= 60 else {
            pruneLock.unlock()
            return
        }
        lastPruneTime = now
        pruneLock.unlock()

        Task.detached(priority: .utility) { [weak self] in
            self?.pruneDiskCacheIfNeeded()
        }
    }

    nonisolated private func pruneDiskCacheIfNeeded() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: diskCacheURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }

        var totalSize: Int64 = 0
        var fileList: [(url: URL, size: Int64, date: Date)] = []
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let date = values.contentModificationDate else { continue }
            totalSize += Int64(size)
            fileList.append((file, Int64(size), date))
        }

        if totalSize > maxDiskBytes {
            fileList.sort { $0.date < $1.date } // oldest first
            for item in fileList {
                try? fileManager.removeItem(at: item.url)
                totalSize -= item.size
                if totalSize < maxDiskBytes * 3 / 4 { // prune down to 15MB
                    break
                }
            }
        }
    }
}

/// Generic avatar view that loads instantly from AvatarImageCache with initials badge fallback.
struct CachedAvatarView: View {
    let url: URL?
    let fallbackText: String
    var fallbackColor: Color = .accentColor

    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            } else {
                Circle()
                    .fill(fallbackColor.gradient)
                    .overlay {
                        Text(fallbackText)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.5))
            }
        }
        .onAppear {
            if let url, let cached = AvatarImageCache.shared.cachedImage(for: url) {
                self.image = cached
            }
        }
        .task(id: url) {
            guard let url else { return }
            if let cached = AvatarImageCache.shared.cachedImage(for: url) {
                self.image = cached
                return
            }
            self.image = await AvatarImageCache.shared.image(for: url)
        }
    }
}
