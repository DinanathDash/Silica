import Foundation
import Observation

/// A file or folder in the explorer tree. Folder contents load lazily on expand.
@Observable
final class FileNode: Identifiable {
    let url: URL
    let name: String
    let isDirectory: Bool
    private(set) var isSymbolicLink: Bool
    private(set) var isBrokenSymlink: Bool
    private(set) var symlinkTarget: String?
    /// Path from the project root, "" for the root itself; used to match ignore rules.
    let relativePath: String

    /// Matched by a .gitignore rule, itself or through an ignored parent folder.
    private(set) var isIgnored: Bool
    /// Dims dotfiles. Off in a git repository, where its ignore rules decide what's
    /// dimmed and tracked dotfolders such as `.github` are part of the project.
    private let dimsDotfiles: Bool
    /// Ignore rules in effect for this node's parent folder.
    @ObservationIgnored private var inheritedRules: GitIgnoreStack
    /// Ignore rules for this folder's children: inherited ones plus its own .gitignore.
    @ObservationIgnored private var childRules: GitIgnoreStack?

    /// `nil` until the folder has been expanded for the first time.
    private(set) var children: [FileNode]?
    var isExpanded = false {
        didSet { if isExpanded { loadChildrenIfNeeded() } }
    }

    var id: URL { url }

    /// Shown dimmed in the tree: gitignored items, and outside a git repository,
    /// dotfiles (which Finder hides).
    var isDimmed: Bool { isIgnored || (dimsDotfiles && name.hasPrefix(".")) }

    /// The project root, with the repository's `info/exclude` and ancestor `.gitignore` rules.
    convenience init(root url: URL) {
        let repository = GitRepository.locate(containing: url)
        let rules = GitIgnoreStack.project(at: url, in: repository)
        // Also for a folder inside a repository, or a worktree, whose `.git` is a file;
        // not for one in a folder the repository ignores.
        let isRepository = repository != nil && rules != nil
        let isSymlink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
        let target = isSymlink ? (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))) : nil
        self.init(
            url: url, isDirectory: true, isSymbolicLink: isSymlink, isBrokenSymlink: false, symlinkTarget: target,
            relativePath: "", isIgnored: false, dimsDotfiles: !isRepository, inheritedRules: rules ?? GitIgnoreStack()
        )
    }

    private init(
        url: URL, isDirectory: Bool, isSymbolicLink: Bool, isBrokenSymlink: Bool, symlinkTarget: String?,
        relativePath: String, isIgnored: Bool, dimsDotfiles: Bool, inheritedRules: GitIgnoreStack
    ) {
        self.url = url
        self.name = url.lastPathComponent
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.isBrokenSymlink = isBrokenSymlink
        self.symlinkTarget = symlinkTarget
        self.relativePath = relativePath
        self.isIgnored = isIgnored
        self.dimsDotfiles = dimsDotfiles
        self.inheritedRules = inheritedRules
    }

    func loadChildrenIfNeeded() {
        guard isDirectory, children == nil else { return }
        children = contents()
    }

    /// Re-reads every loaded folder, keeping existing nodes (and their expansion state).
    /// Ignore rules are re-read too, so editing a .gitignore updates the dimming.
    func reload() {
        // The project root's rules come from outside it, which may have changed too.
        if isDirectory, relativePath.isEmpty { inheritedRules = GitIgnoreStack.project(at: url) }
        guard isDirectory, let old = children else { return }
        childRules = nil
        let newContents = contents()
        let oldURLs = Set(old.map(\.url))
        let newURLs = Set(newContents.map(\.url))

        if oldURLs == newURLs {
            // Files in folder are identical: update rules in-place to prevent SwiftUI list rebuilding and jump
            let freshMap = Dictionary(newContents.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            for kept in old {
                if let fresh = freshMap[kept.url] {
                    kept.isIgnored = fresh.isIgnored
                    kept.inheritedRules = fresh.inheritedRules
                    kept.isSymbolicLink = fresh.isSymbolicLink
                    kept.isBrokenSymlink = fresh.isBrokenSymlink
                    kept.symlinkTarget = fresh.symlinkTarget
                }
                kept.reload()
            }
            return
        }

        let existing = Dictionary(old.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let fresh = newContents.map { node in
            guard let kept = existing[node.url] else { return node }
            kept.isIgnored = node.isIgnored
            kept.inheritedRules = node.inheritedRules
            kept.isSymbolicLink = node.isSymbolicLink
            kept.isBrokenSymlink = node.isBrokenSymlink
            kept.symlinkTarget = node.symlinkTarget
            return kept
        }
        children = fresh
        fresh.forEach { $0.reload() }
    }

    func collapseAll(reclaimMemory: Bool = false) {
        children?.forEach {
            $0.isExpanded = false
            $0.collapseAll(reclaimMemory: reclaimMemory)
        }
        if reclaimMemory && !relativePath.isEmpty {
            children = nil
            childRules = nil
        }
    }

    private static let hiddenNames: Set<String> = [".DS_Store", ".git"]

    private func rulesForChildren() -> GitIgnoreStack {
        if let childRules { return childRules }
        let rules = inheritedRules.adding(GitIgnoreFile(base: relativePath, url: url.appending(path: ".gitignore")))
        childRules = rules
        return rules
    }

    private func contents() -> [FileNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        )) ?? []
        let rules = rulesForChildren()

        return urls
            .filter { !Self.hiddenNames.contains($0.lastPathComponent) }
            .map { childURL in
                let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                let isSymlink = values?.isSymbolicLink ?? false
                let pathString = childURL.path(percentEncoded: false)
                let isDir: Bool
                let isBroken: Bool
                let target: String?
                if isSymlink {
                    // Follow the link so symlinked folders stay expandable in the tree instead of opening as text files.
                    var resolvedIsDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: pathString, isDirectory: &resolvedIsDir)
                    isDir = resolvedIsDir.boolValue
                    isBroken = !exists
                    target = try? FileManager.default.destinationOfSymbolicLink(atPath: pathString)
                } else {
                    isDir = values?.isDirectory ?? false
                    isBroken = false
                    target = nil
                }
                let normalized = URL(
                    filePath: pathString,
                    directoryHint: isDir ? .isDirectory : .notDirectory
                )
                let name = childURL.lastPathComponent
                let path = relativePath.isEmpty ? name : relativePath + "/" + name
                return FileNode(
                    url: normalized,
                    isDirectory: isDir,
                    isSymbolicLink: isSymlink,
                    isBrokenSymlink: isBroken,
                    symlinkTarget: target,
                    relativePath: path,
                    isIgnored: isIgnored || rules.isIgnored(path, isDirectory: isDir),
                    dimsDotfiles: dimsDotfiles,
                    inheritedRules: rules
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }
}
