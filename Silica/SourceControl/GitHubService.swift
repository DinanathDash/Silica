import AppKit
import Foundation
import Observation
import Security

struct GitHubRepository: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let fullName: String
    let ownerLogin: String
    let description: String?
    let isPrivate: Bool
    let isFork: Bool
    let defaultBranch: String?
    let htmlURL: URL
    let pushedAt: Date?

    private struct Owner: Codable {
        let login: String
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, owner, description
        case fullName = "full_name"
        case isPrivate = "private"
        case isFork = "fork"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
        case pushedAt = "pushed_at"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        fullName = try values.decode(String.self, forKey: .fullName)
        ownerLogin = try values.decode(Owner.self, forKey: .owner).login
        description = try values.decodeIfPresent(String.self, forKey: .description)
        isPrivate = try values.decode(Bool.self, forKey: .isPrivate)
        isFork = try values.decode(Bool.self, forKey: .isFork)
        defaultBranch = try values.decodeIfPresent(String.self, forKey: .defaultBranch)
        htmlURL = try values.decode(URL.self, forKey: .htmlURL)
        pushedAt = try values.decodeIfPresent(Date.self, forKey: .pushedAt)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(fullName, forKey: .fullName)
        try values.encode(Owner(login: ownerLogin), forKey: .owner)
        try values.encodeIfPresent(description, forKey: .description)
        try values.encode(isPrivate, forKey: .isPrivate)
        try values.encode(isFork, forKey: .isFork)
        try values.encodeIfPresent(defaultBranch, forKey: .defaultBranch)
        try values.encode(htmlURL, forKey: .htmlURL)
        try values.encodeIfPresent(pushedAt, forKey: .pushedAt)
    }
}

enum GitHubTokenSource: String, Codable, Sendable {
    case token, githubCLI
}

enum GitHubCloneTarget: Hashable, Sendable {
    case githubRepo(String)
    case customURL(String)

    var displayTitle: String {
        switch self {
        case .githubRepo(let fullName): fullName
        case .customURL(let url): url
        }
    }

    var cloneURL: String {
        switch self {
        case .githubRepo(let fullName): "https://github.com/\(fullName).git"
        case .customURL(let url): url
        }
    }

    var repositoryName: String {
        switch self {
        case .githubRepo(let fullName):
            return String(fullName.split(separator: "/").last ?? Substring(fullName))
        case .customURL(let url):
            let trimmed = url.trimmingTrailingSlash
            let last = (trimmed as NSString).lastPathComponent
            let cleaned = last.hasSuffix(".git") ? String(last.dropLast(4)) : last
            return cleaned.isEmpty ? "Repository" : cleaned
        }
    }
}

enum GitHubRepoReference {
    static func fullName(from text: String) -> String? {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var allowsExtraPath = false
        if path.hasPrefix("git@github.com:") {
            path = String(path.dropFirst("git@github.com:".count))
        } else if path.hasPrefix("https://") || path.hasPrefix("http://") {
            guard let url = URLComponents(string: path),
                  url.host?.caseInsensitiveCompare("github.com") == .orderedSame,
                  url.user == nil, url.password == nil, url.port == nil else { return nil }
            path = String(url.path.dropFirst())
            allowsExtraPath = true
        } else if path.hasPrefix("github.com/") {
            path = String(path.dropFirst("github.com/".count))
            allowsExtraPath = true
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, allowsExtraPath || parts.count == 2 else { return nil }
        let owner = String(parts[0])
        var repo = String(parts[1])
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard !owner.isEmpty, !repo.isEmpty,
              owner.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              repo.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return "\(owner)/\(repo)"
    }

    static func cloneTarget(from text: String) -> GitHubCloneTarget? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let fullName = fullName(from: trimmed) {
            return .githubRepo(fullName)
        }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")
            || trimmed.hasPrefix("ssh://") || trimmed.hasPrefix("git@") {
            return .customURL(trimmed)
        }
        return nil
    }
}

enum GitHubError: LocalizedError, Equatable {
    case unauthorized
    case notFound
    case http(Int, String)
    case invalidResponse
    case cloneFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "GitHub did not accept the credentials."
        case .notFound: "That repository was not found, or your account cannot see it."
        case let .http(code, message): "GitHub answered \(code): \(message)"
        case .invalidResponse: "GitHub sent an answer Silica could not read."
        case let .cloneFailed(message): message
        }
    }
}

enum GitHubAPI {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func user(token: String) async throws -> (login: String, name: String?, avatarURL: URL?) {
        let response: UserResponse = try await request(URL(string: "https://api.github.com/user")!, token: token)
        return (response.login, response.name, response.avatar_url)
    }

    static func repositories(token: String) async throws -> [GitHubRepository] {
        var repositories: [GitHubRepository] = []
        for page in 1...10 {
            try Task.checkCancellation()
            let url = URL(string: "https://api.github.com/user/repos?per_page=100&sort=pushed&affiliation=owner,collaborator,organization_member&page=\(page)")!
            let batch: [GitHubRepository] = try await request(url, token: token)
            repositories.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return repositories
    }

    private struct UserResponse: Decodable {
        let login: String
        let name: String?
        let avatar_url: URL?
    }

    private struct ErrorResponse: Decodable {
        let message: String?
    }

    private static func request<Value: Decodable>(_ url: URL, token: String) async throws -> Value {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Silica", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        switch response.statusCode {
        case 200..<300: break
        case 401: throw GitHubError.unauthorized
        case 404: throw GitHubError.notFound
        default:
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.message
                ?? String(decoding: data, as: UTF8.self)
            throw GitHubError.http(response.statusCode, message)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Value.self, from: data)
        } catch {
            throw GitHubError.invalidResponse
        }
    }
}

enum GitHubCredentials {
    private static let service = "com.hieudinh.Silica.github"
    private static let account = "GitHub Token"

    static func storedToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    @discardableResult
    static func store(_ token: String) -> Bool {
        remove()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8)
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func cliToken() async -> String? {
        let res = await GitRunner.shared.runGH(
            arguments: ["auth", "token", "--hostname", "github.com"],
            in: URL(filePath: RealHome.path)
        )
        guard res.isSuccess else { return nil }
        let token = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    static func gitEnvironment(token: String) -> [String: String] {
        [
            "GH_TOKEN": token,
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "credential.https://github.com.helper",
            "GIT_CONFIG_VALUE_0": "",
            "GIT_CONFIG_KEY_1": "credential.https://github.com.helper",
            "GIT_CONFIG_VALUE_1": "!f() { test \"$1\" = get || return 0; echo username=x-access-token; echo \"password=$GH_TOKEN\"; }; f"
        ]
    }
}

/// In-memory and persistent cache for the authenticated GitHub user profile, repositories, and clone flow.
@MainActor @Observable
final class GitHubProfileCache {
    static let shared = GitHubProfileCache()

    private static let cloneDirectoryDefaultsKey = "GitHubCloneDirectory"
    private static let cliDeclinedDefaultsKey = "GitHubCLIDeclined"

    var user: String? {
        didSet { UserDefaults.standard.set(user, forKey: "cachedGitHubUser") }
    }
    var displayName: String? {
        didSet { UserDefaults.standard.set(displayName, forKey: "cachedGitHubDisplayName") }
    }
    var avatarURL: URL? {
        didSet { UserDefaults.standard.set(avatarURL?.absoluteString, forKey: "cachedGitHubAvatarURL") }
    }
    var tokenSource: GitHubTokenSource?

    var isChecking = false
    var cliIsSignedIn = false
    var repositories: [GitHubRepository] = []
    var isLoadingRepositories = false
    var repositoriesError: String?
    var connectionError: String?
    var cloningTarget: GitHubCloneTarget?

    var cloneDirectoryPath: String {
        didSet {
            UserDefaults.standard.set(cloneDirectoryPath, forKey: Self.cloneDirectoryDefaultsKey)
        }
    }

    var cloneDirectoryURL: URL {
        URL(filePath: cloneDirectoryPath).standardizedFileURL
    }

    var isConnected: Bool { user != nil }

    @ObservationIgnored private var cachedToken: String?
    @ObservationIgnored private var repositoriesTask: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?

    init() {
        self.user = UserDefaults.standard.string(forKey: "cachedGitHubUser")
        self.displayName = UserDefaults.standard.string(forKey: "cachedGitHubDisplayName")
        if let str = UserDefaults.standard.string(forKey: "cachedGitHubAvatarURL") {
            self.avatarURL = URL(string: str)
        }
        self.cloneDirectoryPath = UserDefaults.standard.string(forKey: Self.cloneDirectoryDefaultsKey)
            ?? (RealHome.path as NSString).appendingPathComponent("Documents/Projects")
        if GitHubCredentials.storedToken() != nil {
            self.tokenSource = .token
        } else if self.user != nil {
            self.tokenSource = .githubCLI
        }
    }

    func checkStatus(force: Bool = false) async {
        if let existing = statusTask {
            await existing.value
            if !force { return }
        }
        if !force, user != nil, cachedToken != nil { return }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isChecking = true
            defer {
                self.isChecking = false
                self.statusTask = nil
            }
            await self.performCheckStatus(force: force)
        }
        statusTask = task
        await task.value
    }

    private func performCheckStatus(force: Bool) async {
        if let stored = GitHubCredentials.storedToken() {
            do {
                let profile = try await GitHubAPI.user(token: stored)
                applyProfile(login: profile.login, name: profile.name, avatarURL: profile.avatarURL, token: stored, source: .token)
                return
            } catch GitHubError.unauthorized {
                GitHubCredentials.remove()
                cachedToken = nil
                if tokenSource == .token {
                    clearUser()
                }
            } catch {
                cachedToken = stored
                tokenSource = .token
                return
            }
        }

        let cliToken = await GitHubCredentials.cliToken()
        if let cliToken, !cliToken.isEmpty {
            cliIsSignedIn = true
        } else {
            let status = await GitRunner.shared.runGH(arguments: ["auth", "status"], in: URL(filePath: RealHome.path))
            cliIsSignedIn = status.isSuccess
        }

        guard !UserDefaults.standard.bool(forKey: Self.cliDeclinedDefaultsKey) else {
            if tokenSource == .githubCLI { clearUser() }
            return
        }

        if let cliToken {
            if let profile = try? await GitHubAPI.user(token: cliToken) {
                applyProfile(login: profile.login, name: profile.name, avatarURL: profile.avatarURL, token: cliToken, source: .githubCLI)
                return
            }
            if let ghProfile = await fetchProfileViaGHCLI() {
                applyProfile(login: ghProfile.login, name: ghProfile.name, avatarURL: ghProfile.avatarURL, token: cliToken, source: .githubCLI)
                return
            }
        }

        if let ghProfile = await fetchProfileViaGHCLI() {
            applyProfile(login: ghProfile.login, name: ghProfile.name, avatarURL: ghProfile.avatarURL, token: nil, source: .githubCLI)
        } else if force || tokenSource == .githubCLI {
            clearUser()
        }
    }

    func connect(token: String) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        connectionError = nil
        isChecking = true
        defer { isChecking = false }

        do {
            let profile = try await GitHubAPI.user(token: trimmed)
            GitHubCredentials.store(trimmed)
            UserDefaults.standard.removeObject(forKey: Self.cliDeclinedDefaultsKey)
            repositories = []
            applyProfile(login: profile.login, name: profile.name, avatarURL: profile.avatarURL, token: trimmed, source: .token)
        } catch {
            connectionError = (error as? GitHubError) == .unauthorized
                ? "GitHub did not accept that token."
                : error.localizedDescription
        }
    }

    func useGitHubCLI() async {
        connectionError = nil
        UserDefaults.standard.removeObject(forKey: Self.cliDeclinedDefaultsKey)
        repositories = []
        await checkStatus(force: true)
        if user == nil {
            connectionError = "The GitHub CLI is not signed in. Run `gh auth login` first."
        }
    }

    func disconnect() {
        repositoriesTask?.cancel()
        repositoriesTask = nil
        isLoadingRepositories = false
        if tokenSource == .token {
            GitHubCredentials.remove()
        } else if tokenSource == .githubCLI {
            UserDefaults.standard.set(true, forKey: Self.cliDeclinedDefaultsKey)
        }
        clearUser()
        repositories = []
        repositoriesError = nil
        connectionError = nil
    }

    func refreshCLIStatus() async {
        if let token = await GitHubCredentials.cliToken(), !token.isEmpty {
            cliIsSignedIn = true
            return
        }
        let status = await GitRunner.shared.runGH(arguments: ["auth", "status"], in: URL(filePath: RealHome.path))
        cliIsSignedIn = status.isSuccess
    }

    func loadRepositories(force: Bool = false) async {
        if let existing = repositoriesTask {
            if !force {
                await existing.value
                return
            }
            existing.cancel()
            repositoriesTask = nil
        }
        guard force || repositories.isEmpty else { return }

        var task: Task<Void, Never>?
        let created = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingRepositories = true
            self.repositoriesError = nil
            defer {
                if self.repositoriesTask == task {
                    self.isLoadingRepositories = false
                    self.repositoriesTask = nil
                }
            }

            if self.cachedToken == nil {
                await self.checkStatus(force: false)
            }
            guard !Task.isCancelled, self.isConnected else { return }

            if let token = await self.resolveActiveToken() {
                guard !Task.isCancelled, self.isConnected else { return }
                do {
                    let loaded = try await GitHubAPI.repositories(token: token)
                    guard !Task.isCancelled, self.isConnected else { return }
                    self.repositories = loaded
                    return
                } catch is CancellationError {
                    return
                } catch GitHubError.unauthorized {
                    if self.tokenSource == .token {
                        GitHubCredentials.remove()
                        self.clearUser()
                        self.connectionError = "Your GitHub token expired. Connect again."
                    }
                    self.repositoriesError = GitHubError.unauthorized.localizedDescription
                    return
                } catch {
                    if self.tokenSource != .githubCLI {
                        self.repositoriesError = error.localizedDescription
                        return
                    }
                }
            }

            guard !Task.isCancelled, self.tokenSource == .githubCLI || self.user != nil else { return }
            do {
                let loaded = try await self.fetchRepositoriesViaGHCLI()
                guard !Task.isCancelled, self.isConnected else { return }
                self.repositories = loaded
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, self.isConnected {
                    self.repositoriesError = error.localizedDescription
                }
            }
        }
        task = created
        repositoriesTask = created
        await created.value
    }

    func clone(_ target: GitHubCloneTarget) async throws -> URL {
        guard cloningTarget == nil else {
            throw GitHubError.cloneFailed("Another clone is already in progress.")
        }
        cloningTarget = target
        defer { cloningTarget = nil }

        let parent = cloneDirectoryURL
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let baseName = target.repositoryName
        var destination = parent.appending(path: baseName, directoryHint: .isDirectory)

        if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            if let origin = await originURL(at: destination), targetsMatch(origin: origin, target: target) {
                return destination
            }
            var suffix = 2
            repeat {
                destination = parent.appending(path: "\(baseName)-\(suffix)", directoryHint: .isDirectory)
                suffix += 1
            } while FileManager.default.fileExists(atPath: destination.path(percentEncoded: false))
        }

        let token = await resolveActiveToken()
        var env: [String: String] = ["GIT_TERMINAL_PROMPT": "0"]
        if let token, case .githubRepo = target {
            env.merge(GitHubCredentials.gitEnvironment(token: token)) { _, new in new }
        }

        let result = await GitRunner.shared.clone(
            url: target.cloneURL,
            to: destination,
            environment: env
        )

        guard result.isSuccess else {
            // Remove partial directory created during a failed or cancelled clone.
            try? FileManager.default.removeItem(at: destination)
            let line = result.stderr
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last { !$0.isEmpty } ?? "Could not clone repository."
            throw GitHubError.cloneFailed(line)
        }

        return destination
    }

    // MARK: - Helpers

    private func applyProfile(login: String, name: String?, avatarURL: URL?, token: String?, source: GitHubTokenSource) {
        self.cachedToken = token
        self.tokenSource = source
        self.user = login
        self.displayName = name
        self.avatarURL = avatarURL ?? URL(string: "https://github.com/\(login).png?size=96")
        self.connectionError = nil
    }

    private func clearUser() {
        cachedToken = nil
        tokenSource = nil
        user = nil
        displayName = nil
        avatarURL = nil
    }

    private func resolveActiveToken() async -> String? {
        if let cachedToken, !cachedToken.isEmpty {
            return cachedToken
        }
        if let stored = GitHubCredentials.storedToken() {
            cachedToken = stored
            return stored
        }
        if !UserDefaults.standard.bool(forKey: Self.cliDeclinedDefaultsKey),
           let cli = await GitHubCredentials.cliToken() {
            cachedToken = cli
            return cli
        }
        return nil
    }

    private func fetchProfileViaGHCLI() async -> (login: String, name: String?, avatarURL: URL?)? {
        let home = URL(filePath: RealHome.path)
        let statusRes = await GitRunner.shared.runGH(arguments: ["auth", "status"], in: home)
        let output = statusRes.stdout + statusRes.stderr
        var foundUser: String?
        if let range = output.range(of: "account ") {
            let sub = output[range.upperBound...]
            let username = sub.split(separator: " ").first?.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            if let username, !username.isEmpty {
                foundUser = username
            }
        }

        var foundName: String?
        var foundAvatar: URL?
        let apiRes = await GitRunner.shared.runGH(arguments: ["api", "user"], in: home)
        if apiRes.isSuccess, let data = apiRes.stdout.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let login = json["login"] as? String, !login.isEmpty { foundUser = login }
            if let name = json["name"] as? String, !name.isEmpty { foundName = name }
            if let avatar = json["avatar_url"] as? String, let url = URL(string: avatar) { foundAvatar = url }
        }

        guard let login = foundUser else { return nil }
        return (login, foundName, foundAvatar)
    }

    private func fetchRepositoriesViaGHCLI() async throws -> [GitHubRepository] {
        let home = URL(filePath: RealHome.path)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var all: [GitHubRepository] = []
        for page in 1...10 {
            try Task.checkCancellation()
            let endpoint = "user/repos?per_page=100&sort=pushed&affiliation=owner,collaborator,organization_member&page=\(page)"
            let res = await GitRunner.shared.runGH(arguments: ["api", endpoint], in: home)
            try Task.checkCancellation()
            guard res.isSuccess else {
                let message = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitHubError.cloneFailed(message.isEmpty ? "Could not load GitHub repositories." : message)
            }
            guard let data = res.stdout.data(using: .utf8) else { throw GitHubError.invalidResponse }
            let batch = try decoder.decode([GitHubRepository].self, from: data)
            all.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return all
    }

    private func originURL(at directory: URL) async -> String? {
        let res = await GitRunner.shared.run(arguments: ["remote", "get-url", "origin"], in: directory)
        guard res.isSuccess else { return nil }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func targetsMatch(origin: String, target: GitHubCloneTarget) -> Bool {
        switch target {
        case .githubRepo(let fullName):
            return GitHubRepoReference.fullName(from: origin)?.caseInsensitiveCompare(fullName) == .orderedSame
        case .customURL(let url):
            return origin.caseInsensitiveCompare(url) == .orderedSame
        }
    }
}
