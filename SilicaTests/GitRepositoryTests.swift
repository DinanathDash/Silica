import Foundation
import Testing

private nonisolated struct ScratchFolder {
    let url: URL

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "silica-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        url = URL(filePath: GitRepository.canonicalPath(made.path(percentEncoded: false)), directoryHint: .isDirectory)
    }

    var path: String { url.path(percentEncoded: false).trimmingTrailingSlash }

    func path(_ name: String) -> String { (path as NSString).appendingPathComponent(name) }

    func folder(_ name: String) throws {
        try FileManager.default.createDirectory(atPath: path(name), withIntermediateDirectories: true)
    }

    func file(_ name: String, _ text: String = "") throws {
        try folder((name as NSString).deletingLastPathComponent)
        try Data(text.utf8).write(to: URL(filePath: path(name)))
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite("GitRepository.locate")
struct GitRepositoryLocateTests {
    @Test func aProjectThatIsItsRepositorysRoot() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("project/.git")
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("project"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("project/.git"), prefix: ""))
    }

    @Test func aProjectInAFolderOfItsRepository() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repository/.git")
        try scratch.folder("repository/packages/editor")
        let expected = GitRepository(gitDirectory: scratch.path("repository/.git"), prefix: "packages/editor/")
        #expect(GitRepository.locate(containing: URL(filePath: scratch.path("repository/packages/editor"), directoryHint: .isDirectory)) == expected)
        #expect(GitRepository.locate(containing: URL(filePath: scratch.path("repository/packages/editor"), directoryHint: .notDirectory)) == expected)
    }

    @Test func aFolderOutsideAnyRepository() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("plain/folder")
        #expect(GitRepository.locate(containing: URL(filePath: scratch.path("plain/folder"), directoryHint: .isDirectory)) == nil)
    }

    @Test func aGitFileNamesTheGitDirectory() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("main/.git/worktrees/linked")
        try scratch.folder("linked/src")
        try scratch.file("linked/.git", "gitdir: \(scratch.path("main/.git/worktrees/linked"))\n")
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("linked/src"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("main/.git/worktrees/linked"), prefix: "src/"))
    }

    @Test func aGitFileMayNameItRelatively() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("outer/.git/modules/inner")
        try scratch.folder("outer/inner")
        try scratch.file("outer/inner/.git", "gitdir: ../.git/modules/inner\n")
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("outer/inner"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("outer/.git/modules/inner"), prefix: ""))
    }

    @Test func aGitFileThatSaysNothingIsNoRepository() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("outer/.git")
        try scratch.file("outer/inner/.git", "not what git writes\n")
        #expect(GitRepository.locate(containing: URL(filePath: scratch.path("outer/inner"), directoryHint: .isDirectory)) == nil)
    }

    @Test func theGitDirectoryIsNamedWithoutSymlinks() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("real/.git")
        try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: scratch.path("real"))
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("link"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("real/.git"), prefix: ""))
    }

    @Test func aProjectReachedThroughASymlinkInItsRepository() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repository/.git")
        try scratch.folder("repository/packages/editor")
        try FileManager.default.createSymbolicLink(
            atPath: scratch.path("repository/current"), withDestinationPath: scratch.path("repository/packages/editor")
        )
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("repository/current"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("repository/.git"), prefix: "packages/editor/"))
    }

    @Test func aProjectReachedThroughASymlinkFromOutsideItsRepository() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repository/.git")
        try scratch.folder("repository/packages/editor")
        try scratch.folder("elsewhere")
        try FileManager.default.createSymbolicLink(
            atPath: scratch.path("elsewhere/editor"), withDestinationPath: scratch.path("repository/packages/editor")
        )
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("elsewhere/editor"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("repository/.git"), prefix: "packages/editor/"))
    }

    @Test func aSymlinkInARepositoryToAFolderOutsideIt() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repository/.git")
        try scratch.folder("elsewhere/plain")
        try FileManager.default.createSymbolicLink(
            atPath: scratch.path("repository/linked"), withDestinationPath: scratch.path("elsewhere/plain")
        )
        #expect(GitRepository.locate(containing: URL(filePath: scratch.path("repository/linked"), directoryHint: .isDirectory)) == nil)
    }

    @Test func aFolderThatIsMissingIsLookedForByItsPath() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repository/.git")
        let found = GitRepository.locate(containing: URL(filePath: scratch.path("repository/gone/deeper"), directoryHint: .isDirectory))
        #expect(found == GitRepository(gitDirectory: scratch.path("repository/.git"), prefix: "gone/deeper/"))
    }
}

@Suite("FileNode symlinks")
struct FileNodeSymlinkTests {
    @Test func detectsSymlinkedFolderFileAndBrokenLink() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("project/realDir")
        try scratch.file("project/realFile.txt", "hello")
        try FileManager.default.createSymbolicLink(atPath: scratch.path("project/linkDir"), withDestinationPath: scratch.path("project/realDir"))
        try FileManager.default.createSymbolicLink(atPath: scratch.path("project/linkFile"), withDestinationPath: scratch.path("project/realFile.txt"))
        try FileManager.default.createSymbolicLink(atPath: scratch.path("project/broken"), withDestinationPath: scratch.path("project/missing"))

        let root = FileNode(root: URL(filePath: scratch.path("project"), directoryHint: .isDirectory))
        root.loadChildrenIfNeeded()
        let children = Dictionary(uniqueKeysWithValues: (root.children ?? []).map { ($0.name, $0) })

        #expect(children["realDir"]?.isDirectory == true)
        #expect(children["realDir"]?.isSymbolicLink == false)

        #expect(children["linkDir"]?.isDirectory == true)
        #expect(children["linkDir"]?.isSymbolicLink == true)
        #expect(children["linkDir"]?.isBrokenSymlink == false)

        #expect(children["linkFile"]?.isDirectory == false)
        #expect(children["linkFile"]?.isSymbolicLink == true)
        #expect(children["linkFile"]?.isBrokenSymlink == false)

        #expect(children["broken"]?.isDirectory == false)
        #expect(children["broken"]?.isSymbolicLink == true)
        #expect(children["broken"]?.isBrokenSymlink == true)
    }

    @Test func collapseAllReclaimsNonRootSubtrees() throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.file("project/src/nested/File.swift", "let a = 1")

        let root = FileNode(root: URL(filePath: scratch.path("project"), directoryHint: .isDirectory))
        root.loadChildrenIfNeeded()
        let src = try #require(root.children?.first { $0.name == "src" })
        src.isExpanded = true
        let nested = try #require(src.children?.first { $0.name == "nested" })
        nested.isExpanded = true
        #expect(nested.children?.count == 1)

        root.collapseAll(reclaimMemory: true)
        #expect(src.isExpanded == false)
        #expect(src.children == nil)
        #expect(nested.isExpanded == false)
        #expect(nested.children == nil)
        #expect(root.children != nil)
    }
}

@Suite("GitRunner process isolation and cancellation")
struct GitRunnerProcessTests {
    @Test func queuedMutatingTaskCanCancelWithoutBlockingActiveOrOtherRepos() async throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repoA")
        try scratch.folder("repoB")
        let repoA = URL(filePath: scratch.path("repoA"), directoryHint: .isDirectory)
        let repoB = URL(filePath: scratch.path("repoB"), directoryHint: .isDirectory)

        _ = await GitRunner.shared.run(arguments: ["init"], in: repoA)
        _ = await GitRunner.shared.run(arguments: ["init"], in: repoB)

        // Start a mutating command in repoA that waits ~0.8s (using git init via a slow alias is classified read-only unless mutating,
        // so test real mutating serialization with `commit` + hook or `-c` + `add`? Better: run `checkout` or `add` or test `fetch`/slow hook).
        // Git hooks run inside mutating `commit`, so we can deterministically serialize repoA while testing repoB + waiter cancellation.
        try scratch.file("repoA/a.txt", "hello")
        let addRes = await GitRunner.shared.run(arguments: ["add", "a.txt"], in: repoA)
        #expect(addRes.isSuccess)

        let hookURL = repoA.appending(path: ".git/hooks/pre-commit")
        let markerURL = repoA.appending(path: "hook-started")
        let releaseURL = repoA.appending(path: "hook-release")
        let script = """
        #!/bin/sh
        touch "\(markerURL.path(percentEncoded: false))"
        i=0
        while [ ! -f "\(releaseURL.path(percentEncoded: false))" ] && [ $i -lt 200 ]; do
            sleep 0.05
            i=$((i + 1))
        done
        exit 1
        """
        try Data(script.utf8).write(to: hookURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookURL.path(percentEncoded: false))

        let activeTask = Task {
            await GitRunner.shared.run(arguments: ["commit", "-m", "test"], in: repoA)
        }

        // Wait until the pre-commit hook holds repoA's mutation slot.
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: markerURL.path(percentEncoded: false)) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(FileManager.default.fileExists(atPath: markerURL.path(percentEncoded: false)))

        // Unrelated repoB mutation runs and completes before repoA is released.
        try scratch.file("repoB/b.txt", "world")
        let repoBResult = await GitRunner.shared.run(arguments: ["add", "b.txt"], in: repoB)
        #expect(repoBResult.isSuccess)

        // Queued waiter on repoA returns immediately upon cancellation while activeTask is still running.
        let waiterTask = Task {
            await GitRunner.shared.run(arguments: ["add", "a.txt"], in: repoA)
        }
        try await Task.sleep(for: .milliseconds(40))
        waiterTask.cancel()
        let waiterResult = await waiterTask.value
        #expect(!waiterResult.isSuccess)
        #expect(waiterResult.stderr.contains("cancelled"))

        // Release activeTask and verify cancelling the queued waiter did not abort it.
        try Data().write(to: releaseURL)
        let activeResult = await activeTask.value
        #expect(activeResult.exitCode == 1)
    }

    @Test func timeoutTerminatesDescendantProcesses() async throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repo")
        let repo = URL(filePath: scratch.path("repo"), directoryHint: .isDirectory)
        _ = await GitRunner.shared.run(arguments: ["init"], in: repo)

        let pidFile = repo.appending(path: "child.pid")
        // Spawn a backgrounded sleep grandchild inside the git command and wait for it.
        let aliasCmd = "!sh -c 'sleep 30 & echo $! > \"\(pidFile.path(percentEncoded: false))\"; wait'"
        let result = await GitRunner.shared.run(
            arguments: ["-c", "alias.hang=\(aliasCmd)", "hang"],
            in: repo,
            timeout: 0.4
        )
        #expect(!result.isSuccess)
        #expect(result.stderr.contains("timed out"))

        if let pidText = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let childPid = pid_t(pidText) {
            try await Task.sleep(for: .milliseconds(100))
            // kill(pid, 0) fails with ESRCH once the descendant has exited cleanly.
            let alive = kill(childPid, 0) == 0
            if alive { kill(childPid, SIGKILL) }
            #expect(!alive)
        }
    }

    @Test func preCancelledTaskDoesNotLaunchProcess() async throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repo")
        let repo = URL(filePath: scratch.path("repo"), directoryHint: .isDirectory)
        _ = await GitRunner.shared.run(arguments: ["init"], in: repo)

        let marker = repo.appending(path: "should-not-exist")
        let aliasCmd = "!touch \"\(marker.path(percentEncoded: false))\""
        let cancelledTask = Task {
            try? await Task.sleep(for: .milliseconds(10))
            return await GitRunner.shared.run(
                arguments: ["-c", "alias.mark=\(aliasCmd)", "mark"],
                in: repo
            )
        }
        cancelledTask.cancel()
        let result = await cancelledTask.value
        #expect(!result.isSuccess)
        #expect(result.stderr.contains("cancelled"))
        #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
    }

    @Test func inFlightCancellationTerminatesProcessAndDescendants() async throws {
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        try scratch.folder("repo")
        let repo = URL(filePath: scratch.path("repo"), directoryHint: .isDirectory)
        _ = await GitRunner.shared.run(arguments: ["init"], in: repo)

        let pidFile = repo.appending(path: "descendant.pid")
        let aliasCmd = "!sh -c 'sleep 30 & echo $! > \"\(pidFile.path(percentEncoded: false))\"; wait'"
        let task = Task {
            await GitRunner.shared.run(
                arguments: ["-c", "alias.waitlong=\(aliasCmd)", "waitlong"],
                in: repo,
                timeout: 15
            )
        }

        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: pidFile.path(percentEncoded: false)) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(FileManager.default.fileExists(atPath: pidFile.path(percentEncoded: false)))

        task.cancel()
        let result = await task.value
        #expect(!result.isSuccess)
        #expect(result.stderr.contains("cancelled"))

        if let pidText = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let childPid = pid_t(pidText) {
            try await Task.sleep(for: .milliseconds(100))
            let alive = kill(childPid, 0) == 0
            if alive { kill(childPid, SIGKILL) }
            #expect(!alive)
        }
    }
}

