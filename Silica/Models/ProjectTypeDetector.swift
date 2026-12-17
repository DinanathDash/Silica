import AppKit
import CryptoKit
import Foundation
import QuickLookThumbnailing
import SwiftUI

/// The mark a project wears: an emoji, the name of an SF Symbol, or an image file path.
/// Matches Droppy Code's storage and representations.
enum ProjectIcon: Hashable, Sendable, Codable {
    case emoji(String)
    case symbol(String)
    case image(String)

    /// The emoji, when the mark is one.
    var emoji: String? {
        if case .emoji(let value) = self { return value }
        return nil
    }

    /// The symbol's name, when the mark is one.
    var symbolName: String? {
        if case .symbol(let name) = self { return name }
        return nil
    }

    /// The image file path, when the mark is one.
    var imagePath: String? {
        if case .image(let path) = self { return path }
        return nil
    }

    /// The stored form: the kind, a colon, the value.
    var storage: String {
        switch self {
        case .emoji(let value): "emoji:\(value)"
        case .symbol(let name): "symbol:\(name)"
        case .image(let path): "image:\(path)"
        }
    }

    /// Reads the stored form.
    init?(storage: String) {
        guard !storage.isEmpty else { return nil }
        if storage.hasPrefix("emoji:") {
            self = .emoji(String(storage.dropFirst("emoji:".count)))
        } else if storage.hasPrefix("symbol:") {
            self = .symbol(String(storage.dropFirst("symbol:".count)))
        } else if storage.hasPrefix("image:") {
            self = .image(String(storage.dropFirst("image:".count)))
        } else {
            self = .symbol(storage)
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let icon = ProjectIcon(storage: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "An empty project icon"))
        }
        self = icon
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storage)
    }
}

/// Detects the repository or project logo image off the main actor so that Silica can display
/// the real project logo instead of a generic folder mark without stalling rendering.
@MainActor
@Observable
final class ProjectTypeDetector {
    static let shared = ProjectTypeDetector()

    private var cache: [URL: ProjectIcon?] = [:]
    @ObservationIgnored private var inFlightTasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private init() {}

    /// Returns any already-resolved logo image immediately and triggers background detection if uncached.
    static func detectIcon(at directoryURL: URL) -> ProjectIcon? {
        shared.detectIcon(at: directoryURL)
    }

    /// Whether detection has finished at least once for `directoryURL` (even if no custom icon exists).
    static func hasResolvedIcon(at directoryURL: URL) -> Bool {
        shared.hasResolvedIcon(at: directoryURL)
    }

    private func hasResolvedIcon(at directoryURL: URL) -> Bool {
        cache.index(forKey: directoryURL.standardizedFileURL) != nil
    }

    private func detectIcon(at directoryURL: URL) -> ProjectIcon? {
        let standardized = directoryURL.standardizedFileURL
        if let cached = cache[standardized] {
            return cached
        }
        startResolve(for: standardized)
        return nil
    }

    private func startResolve(for standardized: URL) {
        guard inFlightTasks[standardized] == nil else { return }
        let task = Task { @MainActor [weak self] in
            let resolveTask = Task.detached(priority: .utility) {
                await Self.resolveIcon(at: standardized)
            }
            let icon = await withTaskCancellationHandler {
                await resolveTask.value
            } onCancel: {
                resolveTask.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.inFlightTasks.removeValue(forKey: standardized)
            if let existing = self.cache[standardized], existing == icon {
                return
            }
            if let path = icon?.imagePath {
                Self.imageCache.removeObject(forKey: path as NSString)
            }
            self.cache[standardized] = .some(icon)
        }
        inFlightTasks[standardized] = task
    }

    static func cachedImage(at path: String) -> NSImage? {
        let key = path as NSString
        if let cached = imageCache.object(forKey: key) {
            return cached
        }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    /// Refreshes the detection cache in the background without clearing an already-resolved icon mid-scan.
    static func invalidateCache(for directoryURL: URL? = nil) {
        if let directoryURL {
            shared.refreshIcon(for: directoryURL)
        } else {
            for task in shared.inFlightTasks.values { task.cancel() }
            shared.inFlightTasks.removeAll()
            shared.cache.removeAll()
            imageCache.removeAllObjects()
        }
    }

    private func refreshIcon(for directoryURL: URL) {
        let standardized = directoryURL.standardizedFileURL
        inFlightTasks[standardized]?.cancel()
        inFlightTasks.removeValue(forKey: standardized)
        startResolve(for: standardized)
    }

    nonisolated private static func resolveIcon(at url: URL) async -> ProjectIcon? {
        let fm = FileManager.default
        let repoName = url.lastPathComponent.lowercased()

        // 1. Direct candidate logo/icon files in repository (including repo name and favicon variations)
        let directCandidates = [
            "docs/icon.png",
            "docs/logo.png",
            "docs/droppy-logo.png",
            ".github/icon.png",
            ".github/logo.png",
            "icon.png",
            "logo.png",
            "assets/icon.png",
            "assets/logo.png",
            "assets/brand/icon.png",
            "assets/brand/logo.png",
            "public/icon.png",
            "public/logo.png",
            "public/favicon.png",
            "public/favicon.ico",
            "public/favicon.svg",
            "favicon.png",
            "favicon.ico",
            "favicon.svg",
            "\(repoName).png",
            "\(repoName)-logo.png",
            "\(repoName)_logo.png",
            "\(repoName)-icon.png",
            "\(repoName)_icon.png",
            "docs/\(repoName).png",
            "docs/\(repoName)-logo.png",
            "docs/\(repoName)_logo.png",
            "assets/\(repoName).png",
            "assets/\(repoName)-logo.png"
        ]
        for candidate in directCandidates {
            if Task.isCancelled { return nil }
            let candidateURL = url.appendingPathComponent(candidate)
            if fm.fileExists(atPath: candidateURL.path) {
                return .image(candidateURL.path)
            }
        }

        // 2. Search for Apple .icon bundles (Icon Composer), .appiconset, or .icns off the main thread
        if let iconBundle = await findIconBundle(at: url, fm: fm) {
            return .image(iconBundle)
        }

        if let iconAsset = findAppIconAsset(at: url, fm: fm) {
            return .image(iconAsset)
        }

        return nil
    }

    nonisolated private static func findIconBundle(at rootURL: URL, fm: FileManager) async -> String? {
        let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        while let fileURL = enumerator?.nextObject() as? URL {
            if Task.isCancelled { return nil }
            let relativePath = fileURL.path.replacingOccurrences(of: rootURL.path, with: "")
            let components = relativePath.split(separator: "/")
            if components.count > 5 {
                enumerator?.skipDescendants()
                continue
            }
            if components.contains(".git") || components.contains("build.noindex") || components.contains(".build") || components.contains("node_modules") {
                enumerator?.skipDescendants()
                continue
            }

            if fileURL.pathExtension == "icon" {
                enumerator?.skipDescendants()
                if let rendered = await renderedThumbnailPath(for: fileURL) {
                    return rendered
                }
                let assetsURL = fileURL.appendingPathComponent("Assets")
                if let assetFiles = try? fm.contentsOfDirectory(atPath: assetsURL.path) {
                    let candidates = assetFiles.filter {
                        !$0.lowercased().contains("shadow") && ($0.hasSuffix(".png") || $0.hasSuffix(".svg"))
                    }
                    if let mascot = candidates.first(where: { $0.lowercased().contains("mascot") || $0.lowercased().contains("logo") || $0.lowercased().contains("icon") }) {
                        return assetsURL.appendingPathComponent(mascot).path
                    }
                    if let first = candidates.first {
                        return assetsURL.appendingPathComponent(first).path
                    }
                }
            }
        }
        return nil
    }

    /// Renders an Apple Icon Composer (.icon) bundle to a cached PNG using QuickLook asynchronously.
    nonisolated private static func renderedThumbnailPath(for iconBundleURL: URL) async -> String? {
        guard let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.silica.project-icons", isDirectory: true) else {
            return nil
        }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let hash = Insecure.MD5.hash(data: Data(iconBundleURL.path.utf8)).map { String(format: "%02hhx", $0) }.joined()
        let cachedFile = cacheDir.appendingPathComponent("\(hash).png")
        if FileManager.default.fileExists(atPath: cachedFile.path) {
            return cachedFile.path
        }
        let req = QLThumbnailGenerator.Request(fileAt: iconBundleURL, size: CGSize(width: 256, height: 256), scale: 2.0, representationTypes: .thumbnail)
        let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req)
        guard !Task.isCancelled, let generatedImage = rep?.nsImage,
              let tiff = generatedImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }
        try? png.write(to: cachedFile)
        return cachedFile.path
    }

    nonisolated private static func findAppIconAsset(at rootURL: URL, fm: FileManager) -> String? {
        let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        while let fileURL = enumerator?.nextObject() as? URL {
            if Task.isCancelled { return nil }
            let relativePath = fileURL.path.replacingOccurrences(of: rootURL.path, with: "")
            let components = relativePath.split(separator: "/")
            if components.count > 5 {
                enumerator?.skipDescendants()
                continue
            }
            if components.contains(".git") || components.contains("build.noindex") || components.contains(".build") || components.contains("node_modules") {
                enumerator?.skipDescendants()
                continue
            }

            if fileURL.pathExtension == "icns" {
                return fileURL.path
            }

            if fileURL.pathExtension == "appiconset" {
                enumerator?.skipDescendants()
                if let pngs = try? fm.contentsOfDirectory(atPath: fileURL.path) {
                    let images = pngs.filter { $0.hasSuffix(".png") }
                    if let best = images.sorted(by: { $0.count > $1.count }).first {
                        return fileURL.appendingPathComponent(best).path
                    }
                }
            }

            if fileURL.lastPathComponent.contains("logo") && fileURL.pathExtension == "imageset" {
                enumerator?.skipDescendants()
                if let pngs = try? fm.contentsOfDirectory(atPath: fileURL.path) {
                    if let png = pngs.first(where: { $0.hasSuffix(".png") }) {
                        return fileURL.appendingPathComponent(png).path
                    }
                }
            }
        }
        return nil
    }
}

extension RecentProject {
    /// The project's effective mark: detected repo logo image if present,
    /// otherwise nil (which falls back to the generic folder mark).
    @MainActor
    var effectiveIcon: ProjectIcon? {
        ProjectTypeDetector.detectIcon(at: URL(filePath: path))
    }
}

extension WorkspaceModel {
    /// The project's effective mark: detected repo logo image if present,
    /// otherwise nil (which falls back to the generic folder mark).
    @MainActor
    var effectiveIcon: ProjectIcon? {
        ProjectTypeDetector.detectIcon(at: rootURL)
    }
}

/// A project's mark: draws the detected repo logo image, emoji or symbol, or falls back to
/// the Finder folder icon with uniform square sizing across all project items.
struct ProjectIconMark: View {
    let icon: ProjectIcon?
    var fallbackURL: URL? = nil
    var size: CGFloat = 13

    var body: some View {
        Group {
            if let emoji = icon?.emoji {
                Text(verbatim: emoji)
                    .font(.system(size: size * 0.82))
                    .frame(width: size, height: size, alignment: .center)
            } else if let path = icon?.imagePath, let nsImage = ProjectTypeDetector.cachedImage(at: path) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size, alignment: .center)
                    .clipShape(RoundedRectangle(cornerRadius: max(2, size * 0.22), style: .continuous))
            } else if let fallbackURL {
                FileIcon(url: fallbackURL, isDirectory: true, width: size)
                    .frame(width: size, height: size, alignment: .center)
            } else {
                Image(systemName: icon?.symbolName ?? "folder.fill")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 0.75, height: size * 0.75, alignment: .center)
                    .frame(width: size, height: size, alignment: .center)
            }
        }
        .frame(width: size, height: size, alignment: .center)
    }
}
