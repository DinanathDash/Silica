import Foundation

/// The repository a project folder belongs to: its own, or one further up.
nonisolated struct GitRepository: Sendable, Equatable {
    /// Where this working tree's index and HEAD are: `.git` itself, or for a linked
    /// worktree or a submodule, the folder its `.git` file points to. Canonical, as
    /// file system events report paths.
    let gitDirectory: String
    /// The project folder's path inside the working tree, ending in "/", or ""
    /// when the project is the working tree's root.
    let prefix: String

    static func locate(containing root: URL) -> GitRepository? {
        let files = FileManager.default
        // From where the folder really is, as git looks from there too: reached
        // through a symlink, its place in the repository is the one git names
        // its files by, not the symlink's.
        var folder = canonicalPath(root.path(percentEncoded: false)).trimmingTrailingSlash
        var below: [String] = []
        while true {
            let dotGit = (folder as NSString).appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if files.fileExists(atPath: dotGit, isDirectory: &isDirectory) {
                let directory = isDirectory.boolValue ? dotGit : linkedGitDirectory(in: dotGit, of: folder)
                guard let directory else { return nil }
                return GitRepository(
                    gitDirectory: canonicalPath(directory),
                    prefix: below.isEmpty ? "" : below.joined(separator: "/") + "/"
                )
            }
            let parent = (folder as NSString).deletingLastPathComponent
            guard parent != folder, !parent.isEmpty else { return nil }
            below.insert((folder as NSString).lastPathComponent, at: 0)
            folder = parent
        }
    }

    /// Where what every worktree shares is kept, such as `info/exclude`: the git
    /// directory itself, or for a linked worktree, the folder its `commondir` names.
    var commonDirectory: String {
        let file = (gitDirectory as NSString).appendingPathComponent("commondir")
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return gitDirectory }
        let path = text.trimmingCharacters(in: .newlines)
        guard !path.isEmpty else { return gitDirectory }
        let full = path.hasPrefix("/") ? path : (gitDirectory as NSString).appendingPathComponent(path)
        // Resolved as git would: symlinks first, then "..".
        return Self.canonicalPath(full)
    }

    /// The folder a `.git` file names ("gitdir: <path>"), relative to its own folder.
    private static func linkedGitDirectory(in file: String, of folder: String) -> String? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        return path.hasPrefix("/") ? path : (folder as NSString).appendingPathComponent(path)
    }

    /// With symlinks resolved the way the kernel does (`/tmp` to `/private/tmp`,
    /// which `resolvingSymlinksInPath` undoes).
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
