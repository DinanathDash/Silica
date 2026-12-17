import Foundation
import Observation
import SwiftUI

public struct GitAlertItem: Identifiable, Equatable {
    public let id = UUID()
    public let title: String
    public let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

/// Coordinates git status, commits, branches, and worktree operations for a workspace.
@MainActor
@Observable
final class SourceControlModel {
    let rootURL: URL
    private let runner = GitRunner.shared

    private(set) var isGitRepository = false
    private(set) var branchName: String?
    private(set) var lastKnownBranch: String = "development"
    private(set) var remoteHostType: RemoteHostType = .unknown
    private(set) var remoteOriginURL: String?
    private(set) var stagedFiles: [GitFileItem] = []
    private(set) var unstagedFiles: [GitFileItem] = []
    private(set) var commits: [GitCommitItem] = []
    private(set) var branches: [GitBranchItem] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var stashCount: Int = 0
    private(set) var statusVersion: Int = 0
    private(set) var isOperating: Bool = false
    var activeAlert: GitAlertItem?
    var activeAlertError: String? {
        get { activeAlert?.message }
        set {
            if let newValue {
                activeAlert = GitAlertItem(title: "Git Alert", message: newValue)
            } else {
                activeAlert = nil
            }
        }
    }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherRefresh = false
    @ObservationIgnored var onActionFinished: ((_ message: String, _ title: String?, _ isFailure: Bool) -> Void)?
    @ObservationIgnored var onFileDiscarded: ((_ relativePath: String) -> Void)?

    func notifyAction(message: String, title: String? = nil, isFailure: Bool = false) {
        onActionFinished?(message, title, isFailure)
    }

    var commitMessage = ""

    var hasChanges: Bool {
        !stagedFiles.isEmpty || !unstagedFiles.isEmpty
    }

    var totalAdditions: Int {
        stagedFiles.reduce(0) { $0 + $1.additions } + unstagedFiles.reduce(0) { $0 + $1.additions }
    }

    var totalDeletions: Int {
        stagedFiles.reduce(0) { $0 + $1.deletions } + unstagedFiles.reduce(0) { $0 + $1.deletions }
    }

    var repositoryName: String {
        rootURL.lastPathComponent
    }

    // Bounded LRU cache for loaded unified diffs to make tab switching instant without memory bloat
    private let maxDiffCacheEntries = 10
    var diffCache: [String: (groups: [GitDiffView.DiffFileGroup], adds: Int, dels: Int)] = [:]
    @ObservationIgnored private var diffCacheOrder: [String] = []

    func setDiffCache(key: String, value: (groups: [GitDiffView.DiffFileGroup], adds: Int, dels: Int)) {
        diffCache[key] = value
        diffCacheOrder.removeAll { $0 == key }
        diffCacheOrder.append(key)
        while diffCacheOrder.count > maxDiffCacheEntries {
            let evicted = diffCacheOrder.removeFirst()
            diffCache.removeValue(forKey: evicted)
        }
    }

    func invalidateDiffCache(key: String) {
        diffCache.removeValue(forKey: key)
        diffCacheOrder.removeAll { $0 == key }
    }

    func invalidateDiffCache(for relativePath: String? = nil) {
        if let relativePath {
            invalidateDiffCache(key: "working_\(relativePath)")
        } else {
            diffCache = diffCache.filter { !$0.key.hasPrefix("working_") }
            diffCacheOrder.removeAll { $0.hasPrefix("working_") }
        }
    }

    func clearCaches() {
        refreshTask?.cancel()
        refreshTask = nil
        needsAnotherRefresh = false
        autoPruneTask?.cancel()
        autoPruneTask = nil
        diffCache.removeAll()
        diffCacheOrder.removeAll()
    }

    static func parseNumstatPath(_ rawPath: String) -> (newPath: String, oldPath: String?) {
        let trimmed = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
        if let openBrace = trimmed.range(of: "{"),
           let arrow = trimmed.range(of: " => ", range: openBrace.upperBound..<trimmed.endIndex),
           let closeBrace = trimmed.range(of: "}", range: arrow.upperBound..<trimmed.endIndex) {
            let prefix = String(trimmed[..<openBrace.lowerBound])
            let oldPart = String(trimmed[openBrace.upperBound..<arrow.lowerBound])
            let newPart = String(trimmed[arrow.upperBound..<closeBrace.lowerBound])
            let suffix = String(trimmed[closeBrace.upperBound...])
            let oldPath = prefix + oldPart + suffix
            let newPath = prefix + newPart + suffix
            return (newPath, oldPath)
        } else if let arrow = trimmed.range(of: " => ") {
            let oldPath = String(trimmed[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
            let newPath = String(trimmed[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
            return (newPath, oldPath)
        }
        return (trimmed, nil)
    }

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    // MARK: - Refresh Lifecycle

    func refresh() async {
        if let existing = refreshTask {
            needsAnotherRefresh = true
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoading = true
            defer {
                self.isLoading = false
                self.refreshTask = nil
            }
            repeat {
                self.needsAnotherRefresh = false
                await self.performRefresh()
            } while self.needsAnotherRefresh && !Task.isCancelled
        }
        refreshTask = task
        await task.value
    }

    private func performRefresh() async {
        let revParse = await runner.run(arguments: ["rev-parse", "--is-inside-work-tree"], in: rootURL)
        guard !Task.isCancelled else { return }
        guard revParse.isSuccess && revParse.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" else {
            isGitRepository = false
            stagedFiles = []
            unstagedFiles = []
            commits = []
            branches = []
            branchName = nil
            historyBranch = nil
            stashCount = 0
            return
        }

        if !isGitRepository {
            currentCommitLimit = initialCommitLimit
        }
        isGitRepository = true

        // Resolve current branch first so historyBranch can target it immediately, while other reads run in parallel.
        let repoPrefix = GitRepository.locate(containing: rootURL)?.prefix ?? ""
        async let remoteTask = runner.run(arguments: ["config", "--get", "remote.origin.url"], in: rootURL)
        async let statusTask = runner.run(arguments: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-uall", "--", "."], in: rootURL)
        async let numstatTask = runner.run(arguments: ["diff", "--relative", "--numstat"], in: rootURL)
        async let cachedNumstatTask = runner.run(arguments: ["diff", "--cached", "--relative", "--numstat"], in: rootURL)
        async let branchesTask = runner.run(arguments: ["branch", "-a", "--format=%(HEAD) %(refname) %(refname:short)"], in: rootURL)
        async let stashTask = runner.run(arguments: ["stash", "list"], in: rootURL)

        let branchResult = await runner.run(arguments: ["branch", "--show-current"], in: rootURL)
        guard !Task.isCancelled else { return }
        applyBranchResult(branchResult)

        async let commitsLoad: Void = loadCommits()

        let remoteResult = await remoteTask
        let statusResult = await statusTask
        let numstatResult = await numstatTask
        let cachedNumstatResult = await cachedNumstatTask
        let branchesResult = await branchesTask
        let stashResult = await stashTask
        await commitsLoad

        guard !Task.isCancelled else { return }
        applyRemoteResult(remoteResult)
        if statusResult.isSuccess {
            await applyStatusResults(
                statusResult: statusResult,
                numstatResult: numstatResult,
                cachedNumstatResult: cachedNumstatResult,
                repoPrefix: repoPrefix
            )
        }
        applyBranchesResult(branchesResult)
        applyStashResult(stashResult)
    }

    // MARK: - Status & Diff Stats

    private func loadStatus() async {
        let repoPrefix = GitRepository.locate(containing: rootURL)?.prefix ?? ""
        async let branchTask = runner.run(arguments: ["branch", "--show-current"], in: rootURL)
        async let remoteTask = runner.run(arguments: ["config", "--get", "remote.origin.url"], in: rootURL)
        async let statusTask = runner.run(arguments: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-uall", "--", "."], in: rootURL)
        async let numstatTask = runner.run(arguments: ["diff", "--relative", "--numstat"], in: rootURL)
        async let cachedNumstatTask = runner.run(arguments: ["diff", "--cached", "--relative", "--numstat"], in: rootURL)

        let (branchResult, remoteResult, statusResult, numstatResult, cachedNumstatResult) = await (
            branchTask, remoteTask, statusTask, numstatTask, cachedNumstatTask
        )
        guard !Task.isCancelled else { return }

        applyBranchResult(branchResult)
        applyRemoteResult(remoteResult)
        if statusResult.isSuccess {
            await applyStatusResults(
                statusResult: statusResult,
                numstatResult: numstatResult,
                cachedNumstatResult: cachedNumstatResult,
                repoPrefix: repoPrefix
            )
        }
    }

    private func applyBranchResult(_ branchResult: GitRunner.Result) {
        let previousBranch = self.branchName
        let rawBranch = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawBranch.isEmpty {
            self.branchName = rawBranch
            self.lastKnownBranch = rawBranch
        } else {
            self.branchName = "HEAD"
        }
        if self.branchName != previousBranch, let current = self.branchName {
            self.historyBranch = current
            self.currentCommitLimit = self.initialCommitLimit
        }
    }

    private func applyRemoteResult(_ remoteResult: GitRunner.Result) {
        let rawRemote = remoteResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remoteOriginURL = rawRemote.isEmpty ? nil : rawRemote
        let remoteStr = rawRemote.lowercased()
        if remoteStr.contains("github.com") {
            self.remoteHostType = .github
        } else if remoteStr.contains("gitlab") {
            self.remoteHostType = .gitlab
        } else {
            self.remoteHostType = .unknown
        }
    }

    private func applyStatusResults(
        statusResult: GitRunner.Result,
        numstatResult: GitRunner.Result,
        cachedNumstatResult: GitRunner.Result,
        repoPrefix: String = ""
    ) async {
        var unstagedStats: [String: (add: Int, del: Int)] = [:]
        for line in numstatResult.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { continue }
            let add = Int(parts[0]) ?? 0
            let del = Int(parts[1]) ?? 0
            let (path, _) = Self.parseNumstatPath(String(parts[2]))
            unstagedStats[path] = (add, del)
        }

        var stagedStats: [String: (add: Int, del: Int)] = [:]
        for line in cachedNumstatResult.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { continue }
            let add = Int(parts[0]) ?? 0
            let del = Int(parts[1]) ?? 0
            let (path, _) = Self.parseNumstatPath(String(parts[2]))
            stagedStats[path] = (add, del)
        }

        var newStaged: [GitFileItem] = []
        var newUnstaged: [GitFileItem] = []
        var lineCountTargets: [URL] = []

        func strippingPrefix(_ value: String) -> String {
            guard !repoPrefix.isEmpty, value.hasPrefix(repoPrefix) else { return value }
            return String(value.dropFirst(repoPrefix.count))
        }

        let lines = statusResult.stdout.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines {
            guard line.count >= 3 else { continue }
            let indexCode = line[line.startIndex]
            let workTreeCode = line[line.index(after: line.startIndex)]
            let rawPath = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)

            let (path, originalPath): (String, String?) = {
                if rawPath.contains(" -> ") {
                    let parts = rawPath.components(separatedBy: " -> ")
                    let oldP = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
                    let newP = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
                    return (strippingPrefix(newP), strippingPrefix(oldP))
                }
                let clean = rawPath.hasPrefix("\"") && rawPath.hasSuffix("\"")
                    ? String(rawPath.dropFirst().dropLast())
                    : rawPath
                return (strippingPrefix(clean), nil)
            }()

            if indexCode != " " && indexCode != "?" && indexCode != "!" {
                let status = mapStatus(code: indexCode)
                let stat = stagedStats[path] ?? (0, 0)
                if status == .added && stat == (0, 0) && lineCountTargets.count < 50 {
                    lineCountTargets.append(rootURL.appending(path: path))
                }
                newStaged.append(GitFileItem(
                    relativePath: path,
                    originalPath: originalPath,
                    status: status,
                    isStaged: true,
                    additions: stat.add,
                    deletions: stat.del
                ))
            }

            if workTreeCode != " " {
                let status = mapStatus(code: workTreeCode)
                let stat = unstagedStats[path] ?? (0, 0)
                if (status == .untracked || status == .added) && stat == (0, 0) && lineCountTargets.count < 50 {
                    lineCountTargets.append(rootURL.appending(path: path))
                }
                newUnstaged.append(GitFileItem(
                    relativePath: path,
                    originalPath: originalPath,
                    status: status,
                    isStaged: false,
                    additions: stat.add,
                    deletions: stat.del
                ))
            }
        }

        if !lineCountTargets.isEmpty {
            let lineCountsTask = Task.detached(priority: .utility) {
                Self.countFileLinesBatch(for: lineCountTargets)
            }
            let lineCounts = await withTaskCancellationHandler {
                await lineCountsTask.value
            } onCancel: {
                lineCountsTask.cancel()
            }
            guard !Task.isCancelled else { return }

            for idx in newStaged.indices where newStaged[idx].status == .added && newStaged[idx].additions == 0 {
                let fileURL = rootURL.appending(path: newStaged[idx].relativePath)
                if let count = lineCounts[fileURL], count > 0 {
                    newStaged[idx].additions = count
                }
            }
            for idx in newUnstaged.indices where (newUnstaged[idx].status == .untracked || newUnstaged[idx].status == .added) && newUnstaged[idx].additions == 0 {
                let fileURL = rootURL.appending(path: newUnstaged[idx].relativePath)
                if let count = lineCounts[fileURL], count > 0 {
                    newUnstaged[idx].additions = count
                }
            }
        }

        let filesChanged = self.stagedFiles != newStaged || self.unstagedFiles != newUnstaged
        self.stagedFiles = newStaged
        self.unstagedFiles = newUnstaged

        var statusMap: [String: GitFileItem.Status] = [:]
        for item in newStaged {
            statusMap[item.relativePath] = item.status
        }
        for item in newUnstaged {
            if let existing = statusMap[item.relativePath] {
                if item.status.priority > existing.priority {
                    statusMap[item.relativePath] = item.status
                }
            } else {
                statusMap[item.relativePath] = item.status
            }
        }
        self.statusByPath = statusMap
        if filesChanged {
            self.invalidateDiffCache()
            self.statusVersion += 1
        }
    }

    private(set) var statusByPath: [String: GitFileItem.Status] = [:]

    func status(forRelativePath rel: String) -> GitFileItem.Status? {
        if let exact = statusByPath[rel] {
            return exact
        }
        guard !statusByPath.isEmpty else { return nil }
        let prefix = rel.isEmpty ? "" : (rel.hasSuffix("/") ? rel : rel + "/")
        var highest: GitFileItem.Status?
        for (path, status) in statusByPath {
            if path.hasPrefix(prefix) {
                if let current = highest {
                    if status.priority > current.priority { highest = status }
                } else {
                    highest = status
                }
            }
        }
        return highest
    }

    nonisolated private static func countFileLinesBatch(for urls: [URL]) -> [URL: Int] {
        var counts: [URL: Int] = [:]
        var buffer = [UInt8](repeating: 0, count: 65_536)
        for url in urls {
            if Task.isCancelled { break }
            let path = url.path(percentEncoded: false)
            var st = stat()
            guard stat(path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0 && st.st_size <= 512_000 else {
                continue
            }
            let fd = Darwin.open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { _ = Darwin.close(fd) }

            var count = 0
            var lastByte: UInt8 = 0
            var readAny = false
            while !Task.isCancelled {
                let bytesRead = Darwin.read(fd, &buffer, buffer.count)
                if bytesRead > 0 {
                    readAny = true
                    for byte in buffer.prefix(bytesRead) where byte == 0x0A {
                        count += 1
                    }
                    lastByte = buffer[bytesRead - 1]
                } else if bytesRead < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if !Task.isCancelled && readAny && lastByte != 0x0A {
                count += 1
            }
            if !Task.isCancelled {
                counts[url] = count
            }
        }
        return counts
    }

    private func mapStatus(code: Character) -> GitFileItem.Status {
        switch code {
        case "M": .modified
        case "A": .added
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "?": .untracked
        case "!": .ignored
        case "U": .conflict
        default: .unknown
        }
    }

    // MARK: - Commit Files & Diff

    func loadChangedFiles(for commitHash: String) async -> [CommitChangedFile] {
        async let numstatTask = runner.run(arguments: ["show", "--numstat", "--format=", commitHash], in: rootURL)
        async let nameStatusTask = runner.run(arguments: ["show", "--name-status", "--format=", commitHash], in: rootURL)
        let (numstatResult, nameStatusResult) = await (numstatTask, nameStatusTask)
        guard !Task.isCancelled else { return [] }

        var statusMap: [String: (status: GitFileItem.Status, oldPath: String?)] = [:]
        for line in nameStatusResult.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "\t")
            guard parts.count >= 2 else { continue }
            let statusCode = parts[0].first ?? "M"
            let status = mapStatus(code: statusCode)
            if parts.count >= 3 {
                let oldPath = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
                let newPath = String(parts[2]).trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
                statusMap[newPath] = (status, oldPath)
            } else {
                let path = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
                statusMap[path] = (status, nil)
            }
        }

        var files: [CommitChangedFile] = []
        for line in numstatResult.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { continue }
            let add = Int(parts[0]) ?? 0
            let del = Int(parts[1]) ?? 0
            let (newPath, oldPathFromNumstat) = Self.parseNumstatPath(String(parts[2]))
            let statusEntry = statusMap[newPath]
            let status = statusEntry?.status ?? (oldPathFromNumstat != nil ? .renamed : .modified)
            let oldPath = statusEntry?.oldPath ?? oldPathFromNumstat
            files.append(CommitChangedFile(
                relativePath: newPath,
                originalPath: oldPath,
                status: status,
                additions: add,
                deletions: del
            ))
        }
        return files
    }

    func diffForFile(in commitHash: String?, relativePath: String) async -> String {
        if let commitHash {
            let res = await runner.run(arguments: ["-c", "core.quotepath=false", "show", "--find-renames", commitHash, "--", relativePath], in: rootURL)
            return res.stdout
        } else {
            let res = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "HEAD", "--", relativePath], in: rootURL)
            guard !Task.isCancelled else { return "" }
            if !res.stdout.isEmpty {
                return res.stdout
            }
            let cachedDiff = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--cached", "--find-renames", "--", relativePath], in: rootURL)
            guard !Task.isCancelled else { return "" }
            if !cachedDiff.stdout.isEmpty {
                return cachedDiff.stdout
            }
            let workingDiff = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "--", relativePath], in: rootURL)
            guard !Task.isCancelled else { return "" }
            if !workingDiff.stdout.isEmpty {
                return workingDiff.stdout
            }
            // Only synthesize addition diff if the file is genuinely an untracked new file
            if status(forRelativePath: relativePath) == .untracked {
                let fullURL = rootURL.appending(path: relativePath)
                let synthesisTask = Task.detached(priority: .userInitiated) {
                    if Task.isCancelled { return "" }
                    if let values = try? fullURL.resourceValues(forKeys: [.fileSizeKey]),
                       let size = values.fileSize, size > 1_000_000 {
                        return "--- /dev/null\n+++ b/\(relativePath)\n@@ -0,0 +1,1 @@\n+[File is too large to display diff (\(size / 1024) KB)]\n"
                    }
                    guard !Task.isCancelled,
                          let content = try? String(contentsOf: fullURL, encoding: .utf8) else {
                        return ""
                    }
                    var linesCount = 0
                    var body = ""
                    body.reserveCapacity(min(content.utf8.count + content.utf8.count / 16, 1_100_000))
                    content.enumerateLines { line, stop in
                        if Task.isCancelled {
                            stop = true
                            return
                        }
                        linesCount += 1
                        body.append("+")
                        body.append(line)
                        body.append("\n")
                    }
                    guard !Task.isCancelled else { return "" }
                    return "--- /dev/null\n+++ b/\(relativePath)\n@@ -0,0 +1,\(linesCount) @@\n" + body
                }
                return await withTaskCancellationHandler {
                    await synthesisTask.value
                } onCancel: {
                    synthesisTask.cancel()
                }
            }
            return ""
        }
    }

    func diffForBranchCompare(targetBranch: String) async -> String {
        let base = branchName ?? "HEAD"
        let r1 = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "\(targetBranch)...\(base)"], in: rootURL)
        guard !Task.isCancelled else { return "" }
        if !r1.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return r1.stdout
        }
        let r2 = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "\(base)...\(targetBranch)"], in: rootURL)
        guard !Task.isCancelled else { return "" }
        if !r2.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return r2.stdout
        }
        let r3 = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "\(targetBranch)..\(base)"], in: rootURL)
        guard !Task.isCancelled else { return "" }
        if !r3.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return r3.stdout
        }
        let r4 = await runner.run(arguments: ["-c", "core.quotepath=false", "diff", "--find-renames", "\(base)..\(targetBranch)"], in: rootURL)
        return Task.isCancelled ? "" : r4.stdout
    }

    func diffForFullCommit(commitHash: String) async -> String {
        let res = await runner.run(arguments: ["-c", "core.quotepath=false", "show", "--format=", "--find-renames", commitHash], in: rootURL)
        return res.stdout
    }

    func stageFolder(_ path: String) async {
        _ = await runner.run(arguments: ["add", "--", path], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func unstageFolder(_ path: String) async {
        _ = await runner.run(arguments: ["restore", "--staged", "--", path], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func discardFolderChanges(_ path: String) async {
        _ = await runner.run(arguments: ["restore", "--", path], in: rootURL)
        guard !Task.isCancelled else { return }
        _ = await runner.run(arguments: ["clean", "-fd", "--", path], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    private func loadBranches() async {
        let result = await runner.run(arguments: ["branch", "-a", "--format=%(HEAD) %(refname) %(refname:short)"], in: rootURL)
        applyBranchesResult(result)
    }

    private func applyBranchesResult(_ result: GitRunner.Result) {
        guard result.isSuccess else { return }

        var list: [GitBranchItem] = []
        for line in result.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let isCurrent = trimmed.hasPrefix("*")
            let stripped = trimmed.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
            let tokens = stripped.split(separator: " ", maxSplits: 1)
            guard tokens.count == 2 else { continue }
            let refname = String(tokens[0])
            let shortName = String(tokens[1])

            // Skip symbolic remote HEAD refs like origin/HEAD
            if refname.hasSuffix("/HEAD") { continue }

            let isRemote = refname.hasPrefix("refs/remotes/")
            list.append(GitBranchItem(name: shortName, isCurrent: isCurrent, isRemote: isRemote))
        }
        self.branches = list
    }

    let initialCommitLimit = 50
    private let commitPageStep = 20
    private(set) var currentCommitLimit = 50
    private(set) var hasMoreCommits = true
    private(set) var isLoadingMoreCommits = false
    var isInspectingOlderCommit = false

    var hasExtraCommits: Bool {
        currentCommitLimit > initialCommitLimit
    }

    private var autoPruneTask: Task<Void, Never>?

    var maxHistoryLanes: Int {
        commits.map { $0.timelineNode.lane + 1 }.max() ?? 1
    }

    private struct RawCommitData {
        let hash: String
        let shortHash: String
        let parentHashes: [String]
        let refDecorations: [GitRefDecoration]
        let authorName: String
        let authorEmail: String
        let date: Date
        let summary: String
        let body: String
        let filesChanged: Int
        let additions: Int
        let deletions: Int
    }

    private(set) var historyBranch: String? = nil

    func setHistoryBranch(_ branchName: String?) async {
        guard historyBranch != branchName else { return }
        historyBranch = branchName
        currentCommitLimit = initialCommitLimit
        await loadCommits()
    }

    private func loadCommits() async {
        let fetchCount = currentCommitLimit + 1
        var args = [
            "log", "-n", "\(fetchCount)", "--topo-order", "--diff-merges=1", "--shortstat",
            "--pretty=format:\u{1e}%H\u{1f}%h\u{1f}%P\u{1f}%D\u{1f}%an\u{1f}%ae\u{1f}%at\u{1f}%s\u{1f}%b\u{1f}"
        ]
        if let target = historyBranch, !target.isEmpty, target != "all" {
            args.insert(target, at: 1)
        } else {
            args.insert(contentsOf: ["--branches", "--tags", "--remotes", "HEAD"], at: 1)
        }
        async let logTask = runner.run(arguments: args, in: rootURL)
        async let unpushedTask = runner.run(arguments: ["log", "--branches", "--not", "--remotes", "--format=%H"], in: rootURL)
        async let headTask = runner.run(arguments: ["rev-parse", "HEAD"], in: rootURL)

        let (result, unpushedRes, headRes) = await (logTask, unpushedTask, headTask)
        guard !Task.isCancelled, result.isSuccess else { return }

        var rawList: [RawCommitData] = []
        let records = result.stdout.split(separator: "\u{1e}", omittingEmptySubsequences: true)
        self.hasMoreCommits = records.count > currentCommitLimit

        for (index, record) in records.enumerated() {
            guard index < currentCommitLimit else { break }
            let fields = record.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count >= 9 else { continue }

            let hash = String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hash.isEmpty else { continue }
            let shortHash = String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parentHashes = fields[2].split(separator: " ").map(String.init)
            let refDecorations = GitRefDecoration.parse(String(fields[3]))
            let authorName = String(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)
            let authorEmail = String(fields[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            let timestamp = Double(fields[6].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let summary = String(fields[7]).trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(fields[8]).trimmingCharacters(in: .whitespacesAndNewlines)

            // Exclude internal tooling checkpoint commits
            if summary.contains("Droppy Code checkpoint") || refDecorations.contains(where: { $0.rawName.contains("droppy-code") }) {
                continue
            }

            let statString = fields.count > 9 ? String(fields[9]) : ""
            let stats = parseDiffStats(statString)

            rawList.append(RawCommitData(
                hash: hash,
                shortHash: shortHash,
                parentHashes: parentHashes,
                refDecorations: refDecorations,
                authorName: authorName,
                authorEmail: authorEmail,
                date: Date(timeIntervalSince1970: timestamp),
                summary: summary.isEmpty ? "(no commit message)" : summary,
                body: body,
                filesChanged: stats.files,
                additions: stats.additions,
                deletions: stats.deletions
            ))
        }

        var unpushedHashes: Set<String> = []
        if unpushedRes.isSuccess {
            for line in unpushedRes.stdout.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { unpushedHashes.insert(trimmed) }
            }
        }

        var headHash: String?
        if headRes.isSuccess {
            headHash = headRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        self.commits = computeTimeline(from: rawList, unpushedHashes: unpushedHashes, headHash: headHash)
    }

    func loadMoreCommits() async {
        guard !isLoadingMoreCommits && hasMoreCommits else { return }
        isLoadingMoreCommits = true
        defer { isLoadingMoreCommits = false }
        currentCommitLimit += commitPageStep
        await loadCommits()
        scheduleAutoPrune(seconds: 45)
    }

    func scheduleAutoPrune(seconds: TimeInterval = 45) {
        autoPruneTask?.cancel()
        guard hasExtraCommits else { return }
        autoPruneTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.isInspectingOlderCommit {
                self.scheduleAutoPrune(seconds: 30)
                return
            }
            withAnimation(.snappy(duration: 0.2)) {
                self.pruneExtraCommits()
            }
        }
    }

    func cancelAutoPrune() {
        autoPruneTask?.cancel()
        autoPruneTask = nil
    }

    func pruneExtraCommits() {
        cancelAutoPrune()
        guard currentCommitLimit > initialCommitLimit else { return }
        currentCommitLimit = initialCommitLimit
        hasMoreCommits = true
        if commits.count > initialCommitLimit {
            commits = Array(commits.prefix(initialCommitLimit))
        }
    }

    private func parseDiffStats(_ text: String) -> (files: Int, additions: Int, deletions: Int) {
        var files = 0
        var additions = 0
        var deletions = 0

        let parts = text.split(separator: ",")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = trimmed.split(separator: " ")
            guard let count = words.first.flatMap({ Int($0) }) else { continue }
            if trimmed.contains("file") {
                files = count
            } else if trimmed.contains("insertion") {
                additions = count
            } else if trimmed.contains("deletion") {
                deletions = count
            }
        }
        return (files, additions, deletions)
    }

    private func computeTimeline(from rawCommits: [RawCommitData], unpushedHashes: Set<String> = [], headHash: String? = nil) -> [GitCommitItem] {
        let maxAllowedLanes = 16
        var activeLanes: [String?] = []
        var items: [GitCommitItem] = []

        for raw in rawCommits {
            let lane: Int
            let hadIncoming: Bool
            var incomingMergeLanes: [Int] = []

            // 1. Locate all lanes expecting this commit
            let matchingIndices = activeLanes.indices.filter { activeLanes[$0] == raw.hash }

            if !matchingIndices.isEmpty {
                lane = matchingIndices[0]
                hadIncoming = true
                if matchingIndices.count > 1 {
                    for mergeIdx in matchingIndices.dropFirst() {
                        incomingMergeLanes.append(min(mergeIdx, maxAllowedLanes - 1))
                        activeLanes[mergeIdx] = nil // Freed as it joins into this node
                    }
                }
            } else {
                if let freeIndex = activeLanes.firstIndex(of: nil) {
                    lane = freeIndex
                } else {
                    lane = activeLanes.count
                    activeLanes.append(nil)
                }
                hadIncoming = false
            }

            let clampedLane = min(lane, maxAllowedLanes - 1)

            // 2. Passing lanes: active tracks neither consumed nor joined
            var passingLanes: [Int] = []
            for (i, target) in activeLanes.enumerated() where i != lane && target != nil && !matchingIndices.contains(i) {
                passingLanes.append(min(i, maxAllowedLanes - 1))
            }

            // 3. Outgoing connections to parents
            var outgoing: [GitTimelineNode.Connection] = []

            if raw.parentHashes.isEmpty {
                // Root commit ends this track
                activeLanes[lane] = nil
            } else if raw.parentHashes.count == 1 {
                let p0 = raw.parentHashes[0]
                activeLanes[lane] = p0
                outgoing.append(.init(fromLane: clampedLane, toLane: clampedLane, colorLane: clampedLane))
            } else {
                // Merge commit with 2 or more parents (P0 = trunk / continued branch, P1..Pn = incoming branches)
                let p0 = raw.parentHashes[0]
                activeLanes[lane] = p0
                outgoing.append(.init(fromLane: clampedLane, toLane: clampedLane, colorLane: clampedLane))

                for pk in raw.parentHashes.dropFirst() {
                    if let targetLane = activeLanes.firstIndex(of: pk) {
                        outgoing.append(.init(fromLane: clampedLane, toLane: min(targetLane, maxAllowedLanes - 1), colorLane: min(targetLane, maxAllowedLanes - 1)))
                    } else {
                        // Always allocate auxiliary branch lanes to the right of the current lane
                        var newLane = -1
                        for i in (clampedLane + 1)..<activeLanes.count {
                            if activeLanes[i] == nil {
                                newLane = i
                                break
                            }
                        }
                        if newLane == -1 {
                            newLane = activeLanes.count
                            activeLanes.append(pk)
                        } else {
                            activeLanes[newLane] = pk
                        }
                        let targetClamped = min(newLane, maxAllowedLanes - 1)
                        outgoing.append(.init(fromLane: clampedLane, toLane: targetClamped, colorLane: targetClamped))
                    }
                }
            }

            // 4. Compact trailing empty slots
            while activeLanes.last == Optional<String>.none {
                activeLanes.removeLast()
            }

            let allLanesInRow = [clampedLane] + passingLanes + incomingMergeLanes + outgoing.map(\.toLane) + outgoing.map(\.fromLane)
            let maxLane = min(allLanesInRow.max() ?? clampedLane, maxAllowedLanes - 1)

            let node = GitTimelineNode(
                lane: clampedLane,
                hasIncoming: hadIncoming,
                incomingMergeLanes: Array(Set(incomingMergeLanes)).sorted(),
                outgoingConnections: outgoing,
                passingLanes: Array(Set(passingLanes)).sorted(),
                maxLanes: maxLane
            )

            items.append(GitCommitItem(
                hash: raw.hash,
                shortHash: raw.shortHash,
                parentHashes: raw.parentHashes,
                refDecorations: raw.refDecorations,
                authorName: raw.authorName,
                authorEmail: raw.authorEmail,
                date: raw.date,
                summary: raw.summary,
                body: raw.body,
                filesChanged: raw.filesChanged,
                additions: raw.additions,
                deletions: raw.deletions,
                timelineNode: node,
                isUnpushed: unpushedHashes.contains(raw.hash),
                isHead: raw.hash == headHash
            ))
        }

        return items
    }

    // MARK: - Actions

    private func performMutation(_ operation: () async -> Void) async {
        guard !isOperating else { return }
        isOperating = true
        defer { isOperating = false }
        await operation()
    }

    private func performMutation<T>(_ fallback: T, operation: () async -> T) async -> T {
        guard !isOperating else { return fallback }
        isOperating = true
        defer { isOperating = false }
        return await operation()
    }

    func stageFile(_ file: GitFileItem) async {
        _ = await runner.run(arguments: ["add", "--", file.relativePath], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func unstageFile(_ file: GitFileItem) async {
        _ = await runner.run(arguments: ["restore", "--staged", "--", file.relativePath], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func stageAll() async {
        _ = await runner.run(arguments: ["add", "-A"], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func unstageAll() async {
        _ = await runner.run(arguments: ["restore", "--staged", "."], in: rootURL)
        guard !Task.isCancelled else { return }
        await loadStatus()
    }

    func discardChanges(for file: GitFileItem) async {
        if file.status == .untracked {
            let fullURL = rootURL.appending(path: file.relativePath)
            try? FileManager.default.removeItem(at: fullURL)
        } else {
            _ = await runner.run(arguments: ["restore", "--", file.relativePath], in: rootURL)
        }
        invalidateDiffCache(for: file.relativePath)
        guard !Task.isCancelled else { return }
        await loadStatus()
        onFileDiscarded?(file.relativePath)
    }

    func discardAllChanges() async {
        await performMutation {
            _ = await runner.run(arguments: ["restore", "."], in: rootURL)
            guard !Task.isCancelled else { return }
            _ = await runner.run(arguments: ["clean", "-fd"], in: rootURL)
            invalidateDiffCache()
            guard !Task.isCancelled else { return }
            await loadStatus()
            onFileDiscarded?("")
            notifyAction(message: "Discarded all uncommitted changes", title: "Changes Discarded", isFailure: false)
        }
    }

    func cleanErrorMessage(_ raw: String, fallback: String) -> String {
        var clean = raw
        let prefixesToRemove = ["error:", "fatal:", "warning:", "Aborting", "hint:"]
        for prefix in prefixesToRemove {
            clean = clean.replacingOccurrences(of: prefix, with: "", options: .caseInsensitive)
        }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? fallback : clean
    }

    func parseGitError(_ raw: String, fallbackTitle: String, fallbackMessage: String) -> GitAlertItem {
        let lower = raw.lowercased()

        if lower.contains("authentication failed") ||
           lower.contains("invalid username or password") ||
           lower.contains("could not read username") ||
           lower.contains("permission denied (publickey)") ||
           lower.contains("returned error: 401") ||
           lower.contains("returned error: 403") {
            return GitAlertItem(
                title: "Authentication Failed",
                message: "Git couldn't verify your account credentials. Please check your username, personal access token, or SSH key for this repository."
            )
        }

        if lower.contains("no upstream branch") ||
           lower.contains("set-upstream") ||
           lower.contains("no tracking information") {
            return GitAlertItem(
                title: "No Remote Branch Linked",
                message: "This branch hasn't been connected to a remote branch yet. Push with tracking enabled or publish your branch to the remote repository."
            )
        }

        if lower.contains("updates were rejected") ||
           lower.contains("fetch first") ||
           lower.contains("non-fast-forward") ||
           lower.contains("failed to push some refs") {
            return GitAlertItem(
                title: "Remote Has Newer Changes",
                message: "The remote repository has new commits that you don't have on your computer yet. Pull the latest changes first to combine them before pushing."
            )
        }

        if lower.contains("would be overwritten by checkout") ||
           lower.contains("would be overwritten by merge") ||
           lower.contains("please commit your changes or stash them") {
            return GitAlertItem(
                title: "Uncommitted Changes Conflict",
                message: "You have local edits in your files that would be overwritten. Please commit your changes or stash them in the Changes tab before continuing."
            )
        }

        if lower.contains("automatic merge failed") ||
           lower.contains("merge conflict") ||
           lower.contains("conflict in") ||
           lower.contains("fix conflicts") {
            return GitAlertItem(
                title: "Merge Conflict",
                message: "Changes from both branches overlap in the same files. Open the affected files to resolve the conflicts, then stage and commit your changes."
            )
        }

        if lower.contains("already exists") {
            return GitAlertItem(
                title: "Branch Already Exists",
                message: "A branch with this name already exists in your repository. Please choose a different name or switch to the existing branch."
            )
        }

        if lower.contains("is not fully merged") {
            return GitAlertItem(
                title: "Branch Has Unmerged Work",
                message: "This branch contains commits that haven't been merged into your main branch. Delete it with force if you are sure you want to discard those changes."
            )
        }

        if lower.contains("could not resolve host") ||
           lower.contains("unable to access") ||
           lower.contains("failed to connect") ||
           lower.contains("connection refused") ||
           lower.contains("network is unreachable") ||
           lower.contains("timed out") {
            return GitAlertItem(
                title: "Connection Failed",
                message: "Git couldn't reach the server. Please check your internet connection and verify that the remote server address is reachable."
            )
        }

        if lower.contains("repository not found") ||
           lower.contains("does not appear to be a git repository") {
            return GitAlertItem(
                title: "Repository Not Found",
                message: "The remote repository could not be found. Make sure the URL is typed correctly and that your account has permission to access it."
            )
        }

        if lower.contains("protected branch") ||
           lower.contains("pre-receive hook declined") ||
           lower.contains("protected branch update failed") ||
           lower.contains("gh006") {
            return GitAlertItem(
                title: "Protected Branch",
                message: "This branch is protected by repository rules. You cannot push changes directly to it. Please create a new branch and open a pull request instead."
            )
        }

        if lower.contains("index.lock") ||
           lower.contains("another git process seems to be running") {
            return GitAlertItem(
                title: "Git Is Busy",
                message: "Another Git operation is currently running or a previous task was interrupted. Wait a few moments, or delete the '.git/index.lock' file if it stays locked."
            )
        }

        if lower.contains("nothing to commit") {
            return GitAlertItem(
                title: "Nothing to Commit",
                message: "There are no changes staged for this commit. Stage the files you want to include before committing."
            )
        }

        if lower.contains("no stash entries found") ||
           lower.contains("is not a valid reference") {
            return GitAlertItem(
                title: "No Stash Found",
                message: "There are no saved stashes to restore or delete in this repository."
            )
        }

        if lower.contains("cannot pull with rebase") ||
           lower.contains("cannot rebase: you have unstaged changes") {
            return GitAlertItem(
                title: "Unstaged Edits Detected",
                message: "Git cannot update while you have unstaged changes in your working tree. Please stash or commit your files before pulling."
            )
        }

        if lower.contains("not a valid branch name") ||
           lower.contains("is not a valid branch name") {
            return GitAlertItem(
                title: "Invalid Branch Name",
                message: "Branch names cannot contain spaces, colons, backslashes, or control characters. Please use letters, numbers, hyphens, and slashes."
            )
        }

        if lower.contains("not a git repository") {
            return GitAlertItem(
                title: "Not a Git Repository",
                message: "This directory is not a Git repository. Click 'Initialize Repository' to start tracking changes."
            )
        }

        if lower.contains("no such remote") ||
           lower.contains("no remote repository specified") {
            return GitAlertItem(
                title: "No Remote Configured",
                message: "This repository has no remote server linked. Add a remote origin before pushing or pulling."
            )
        }

        let cleaned = cleanErrorMessage(raw, fallback: fallbackMessage)
        return GitAlertItem(title: fallbackTitle, message: cleaned)
    }

    func commit() async -> Bool {
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        return await performMutation(false) {
            // If no staged changes exist but unstaged changes do, offer auto-staging or stage tracked
            if stagedFiles.isEmpty && !unstagedFiles.isEmpty {
                _ = await runner.run(arguments: ["add", "-u"], in: rootURL)
                guard !Task.isCancelled else { return false }
            }

            let result = await runner.run(arguments: ["commit", "-m", trimmed], in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                commitMessage = ""
                errorMessage = nil
                await refresh()
                notifyAction(message: trimmed, title: "Commit Created", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Commit Failed", fallbackMessage: "Could not create commit.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    func push() async {
        await performMutation {
            let result = await runner.run(arguments: ["push"], in: rootURL)
            guard !Task.isCancelled else { return }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Pushed commits to remote", title: "Git Push Succeeded", isFailure: false)
                return
            }

            let lower = result.stderr.lowercased()
            // If push failed because no upstream branch exists, auto-link to remote and push
            if (lower.contains("no upstream branch") || lower.contains("set-upstream") || lower.contains("no tracking information")),
               let branch = branchName, !branch.isEmpty, branch != "HEAD" {
                let remotesRes = await runner.run(arguments: ["remote"], in: rootURL)
                guard !Task.isCancelled else { return }
                let remotes = remotesRes.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                let targetRemote = remotes.contains("origin") ? "origin" : (remotes.first ?? "origin")

                if !targetRemote.isEmpty && (remoteOriginURL != nil || !remotes.isEmpty) {
                    let upstreamRes = await runner.run(arguments: ["push", "--set-upstream", targetRemote, branch], in: rootURL)
                    guard !Task.isCancelled else { return }
                    if upstreamRes.isSuccess {
                        errorMessage = nil
                        await refresh()
                        notifyAction(message: "Pushed and linked \(branch) to \(targetRemote)", title: "Git Push Succeeded", isFailure: false)
                        return
                    } else {
                        let alert = parseGitError(upstreamRes.stderr, fallbackTitle: "Push Failed", fallbackMessage: "Could not push and link branch to remote.")
                        errorMessage = alert.message
                        activeAlert = alert
                        notifyAction(message: alert.message, title: alert.title, isFailure: true)
                        return
                    }
                }
            }

            let alert = parseGitError(result.stderr, fallbackTitle: "Push Failed", fallbackMessage: "Could not push commits to the remote repository.")
            errorMessage = alert.message
            activeAlert = alert
            notifyAction(message: alert.message, title: alert.title, isFailure: true)
        }
    }

    func publishCurrentBranch() async {
        guard let branch = branchName, !branch.isEmpty, branch != "HEAD" else {
            let alert = GitAlertItem(title: "Cannot Publish", message: "Cannot publish branch in detached HEAD state.")
            activeAlert = alert
            notifyAction(message: alert.message, title: alert.title, isFailure: true)
            return
        }
        await performMutation {
            let remotesRes = await runner.run(arguments: ["remote"], in: rootURL)
            guard !Task.isCancelled else { return }
            let remotes = remotesRes.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let targetRemote = remotes.contains("origin") ? "origin" : (remotes.first ?? "origin")

            let result = await runner.run(arguments: ["push", "--set-upstream", targetRemote, branch], in: rootURL)
            guard !Task.isCancelled else { return }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Published “\(branch)” to \(targetRemote)", title: "Branch Published", isFailure: false)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Publish Branch Failed", fallbackMessage: "Could not publish branch to remote.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
            }
        }
    }

    func pull() async {
        await performMutation {
            let result = await runner.run(arguments: ["pull"], in: rootURL)
            guard !Task.isCancelled else { return }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Pulled latest updates from remote", title: "Git Pull Succeeded", isFailure: false)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Pull Failed", fallbackMessage: "Could not pull updates from the remote repository.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
            }
        }
    }

    func fetch(prune: Bool = false) async {
        await performMutation {
            var args = ["fetch"]
            if prune {
                args.append("--prune")
            }
            let result = await runner.run(arguments: args, in: rootURL)
            guard !Task.isCancelled else { return }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: prune ? "Fetched and pruned remote tracking branches" : "Fetched latest remote tracking branches", title: "Git Fetch Succeeded", isFailure: false)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Fetch Failed", fallbackMessage: "Could not fetch changes from the remote repository.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
            }
        }
    }

    private func loadStashCount() async {
        let result = await runner.run(arguments: ["stash", "list"], in: rootURL)
        applyStashResult(result)
    }

    private func applyStashResult(_ result: GitRunner.Result) {
        guard result.isSuccess else {
            stashCount = 0
            return
        }
        let lines = result.stdout.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        stashCount = lines.count
    }

    @discardableResult
    func stash(message: String? = nil) async -> Bool {
        await performMutation(false) {
            var args = ["stash", "push", "-u"]
            if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                args.append(contentsOf: ["-m", msg])
            }
            let result = await runner.run(arguments: args, in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Saved working changes to stash", title: "Stash Created", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Stash Failed", fallbackMessage: "Could not stash working changes.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    @discardableResult
    func popStash() async -> Bool {
        await performMutation(false) {
            let result = await runner.run(arguments: ["stash", "pop"], in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Popped and applied latest stash", title: "Stash Popped", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Pop Stash Failed", fallbackMessage: "Could not restore the latest stash.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    @discardableResult
    func applyStash() async -> Bool {
        await performMutation(false) {
            let result = await runner.run(arguments: ["stash", "apply"], in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Applied latest stash changes", title: "Stash Applied", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Apply Stash Failed", fallbackMessage: "Could not apply the latest stash.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    @discardableResult
    func dropStash() async -> Bool {
        await performMutation(false) {
            let result = await runner.run(arguments: ["stash", "drop"], in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Dropped latest stash", title: "Stash Dropped", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Drop Stash Failed", fallbackMessage: "Could not drop the latest stash.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    @discardableResult
    func checkout(branch: GitBranchItem) async -> (success: Bool, error: String?) {
        let branchName = branch.isRemote ? String(branch.name.split(separator: "/").dropFirst().joined(separator: "/")) : branch.name
        return await performMutation((false, "Another Git operation is already in progress.")) {
            let result = await runner.run(arguments: ["checkout", branchName], in: rootURL)
            guard !Task.isCancelled else { return (false, "Cancelled") }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Switched to branch “\(branchName)”", title: "Checkout Succeeded", isFailure: false)
                return (true, nil)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Checkout Failed", fallbackMessage: "Could not switch to branch “\(branchName)”.")
                errorMessage = alert.message
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return (false, result.stderr)
            }
        }
    }

    func createBranch(name: String, from baseBranch: String? = nil) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await performMutation(false) {
            var args = ["checkout", "-b", trimmed]
            if let base = baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
                args.append(base)
            }
            let result = await runner.run(arguments: args, in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Created and switched to branch “\(trimmed)”", title: "Branch Created", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Create Branch Failed", fallbackMessage: "Failed to create branch “\(trimmed)”.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    var isDetachedHead: Bool {
        branchName == "HEAD" || branchName == nil
    }

    @discardableResult
    func checkoutCommit(_ commitHash: String) async -> (success: Bool, error: String?) {
        await performMutation((false, "Another Git operation is already in progress.")) {
            let result = await runner.run(arguments: ["checkout", commitHash], in: rootURL)
            guard !Task.isCancelled else { return (false, "Cancelled") }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Checked out commit \(commitHash.prefix(7))", title: "Checkout Succeeded", isFailure: false)
                return (true, nil)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Checkout Failed", fallbackMessage: "Could not checkout commit “\(commitHash)”.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return (false, result.stderr)
            }
        }
    }

    @discardableResult
    func cherryPick(commitHash: String) async -> (success: Bool, error: String?) {
        await performMutation((false, "Another Git operation is already in progress.")) {
            let result = await runner.run(arguments: ["cherry-pick", commitHash], in: rootURL)
            guard !Task.isCancelled else { return (false, "Cancelled") }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Cherry-picked commit \(commitHash.prefix(7))", title: "Cherry-pick Succeeded", isFailure: false)
                return (true, nil)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Cherry-pick Failed", fallbackMessage: "Could not cherry-pick commit “\(commitHash)”.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return (false, result.stderr)
            }
        }
    }

    @discardableResult
    func returnToLatestBranch() async -> Bool {
        await performMutation(false) {
            let target = lastKnownBranch.isEmpty ? "development" : lastKnownBranch
            let result = await runner.run(arguments: ["checkout", target], in: rootURL)
            guard !Task.isCancelled else { return false }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Switched to branch “\(target)”", title: "Checkout Succeeded", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Switch Branch Failed", fallbackMessage: "Could not return to branch “\(target)”.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    func deleteBranch(branch: GitBranchItem, force: Bool = true) async -> Bool {
        guard !branch.isCurrent else { return false }
        return await performMutation(false) {
            let result: GitRunner.Result
            if branch.isRemote {
                let parts = branch.name.split(separator: "/", maxSplits: 1)
                if parts.count == 2 {
                    let remote = String(parts[0])
                    let remoteBranch = String(parts[1])
                    result = await runner.run(arguments: ["push", remote, "--delete", remoteBranch], in: rootURL)
                } else {
                    result = await runner.run(arguments: ["branch", "-r", "-d", branch.name], in: rootURL)
                }
            } else {
                let safeResult = await runner.run(arguments: ["branch", "-d", branch.name], in: rootURL)
                guard !Task.isCancelled else { return false }
                if !safeResult.isSuccess && force {
                    result = await runner.run(arguments: ["branch", "-D", branch.name], in: rootURL)
                } else {
                    result = safeResult
                }
            }
            guard !Task.isCancelled else { return false }

            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Deleted branch “\(branch.name)”", title: "Branch Deleted", isFailure: false)
                return true
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Delete Branch Failed", fallbackMessage: "Failed to delete branch “\(branch.name)”.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
                return false
            }
        }
    }

    func initializeRepository() async {
        await performMutation {
            let result = await runner.run(arguments: ["init"], in: rootURL)
            guard !Task.isCancelled else { return }
            if result.isSuccess {
                errorMessage = nil
                await refresh()
                notifyAction(message: "Initialized new Git repository", title: "Git Initialized", isFailure: false)
            } else {
                let alert = parseGitError(result.stderr, fallbackTitle: "Init Failed", fallbackMessage: "Failed to initialize repository.")
                errorMessage = alert.message
                activeAlert = alert
                notifyAction(message: alert.message, title: alert.title, isFailure: true)
            }
        }
    }

    /// Generates the web URL to open a specific commit in the user's browser.
    func commitWebURL(for commitHash: String) -> URL? {
        guard let remote = remoteOriginURL, !remote.isEmpty else { return nil }
        var cleanRemote = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanRemote.hasSuffix(".git") {
            cleanRemote.removeLast(4)
        }
        if cleanRemote.hasPrefix("git@") {
            if let colonIndex = cleanRemote.firstIndex(of: ":") {
                let host = cleanRemote[cleanRemote.index(cleanRemote.startIndex, offsetBy: 4)..<colonIndex]
                let path = cleanRemote[cleanRemote.index(after: colonIndex)...]
                cleanRemote = "https://\(host)/\(path)"
            }
        } else if cleanRemote.hasPrefix("ssh://git@") {
            cleanRemote = cleanRemote.replacingOccurrences(of: "ssh://git@", with: "https://")
        }

        guard var components = URLComponents(string: cleanRemote) else { return nil }
        components.scheme = "https"
        let base = components.string ?? cleanRemote
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base

        if remoteHostType == .gitlab {
            return URL(string: "\(trimmedBase)/-/commit/\(commitHash)")
        } else {
            return URL(string: "\(trimmedBase)/commit/\(commitHash)")
        }
    }

    // MARK: - Blame

    func blame(of relativePath: String) async -> [GitBlameLine] {
        guard isGitRepository, !relativePath.isEmpty else { return [] }
        let res = await runner.run(arguments: ["blame", "--porcelain", "--", relativePath], in: rootURL)
        guard res.isSuccess else { return [] }

        struct Commit { var author = ""; var time: TimeInterval = 0; var summary = "" }
        var commits: [String: Commit] = [:]
        var lines: [GitBlameLine] = []
        var current = ""

        for record in res.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            if record.first == "\t" {
                let commit = commits[current] ?? Commit()
                lines.append(GitBlameLine(
                    hash: current,
                    author: commit.author,
                    date: Date(timeIntervalSince1970: commit.time),
                    summary: commit.summary
                ))
                continue
            }
            let line = String(record)
            let space = line.firstIndex(of: " ") ?? line.endIndex
            let key = line[..<space]
            let value = space < line.endIndex ? String(line[line.index(after: space)...]) : ""
            switch key {
            case "author":
                commits[current, default: Commit()].author = value
            case "author-time":
                commits[current, default: Commit()].time = TimeInterval(value) ?? 0
            case "summary":
                commits[current, default: Commit()].summary = value
            default:
                if key.count >= 40, key.allSatisfy(\.isHexDigit) {
                    current = String(key)
                }
            }
        }
        return lines
    }
}
