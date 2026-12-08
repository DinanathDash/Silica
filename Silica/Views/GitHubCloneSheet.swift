import AppKit
import SwiftUI

enum GitHubCloneDirectoryPicker {
    @MainActor
    static func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Select"
        panel.message = "Choose default folder to clone GitHub repositories into"
        panel.directoryURL = GitHubProfileCache.shared.cloneDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            GitHubProfileCache.shared.cloneDirectoryPath = url.path(percentEncoded: false)
        }
    }
}

/// Inline GitHub repository picker and URL clone view used in Welcome/Empty windows and Settings.
struct GitHubCloneView: View {
    enum Style {
        case rightPane
        case settingsInline
    }

    let style: Style
    let onDismiss: () -> Void
    let onCloned: @MainActor (GitHubCloneTarget, URL) -> Void

    private var gitHub: GitHubProfileCache { .shared }

    @State private var search = ""
    @State private var selectedTarget: GitHubCloneTarget?
    @State private var cloneError: String?
    @State private var showsTokenInput = false
    @State private var tokenInput = ""
    @FocusState private var searchFocused: Bool

    private var filteredRepositories: [GitHubRepository] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return gitHub.repositories.filter {
            query.isEmpty
                || $0.fullName.localizedCaseInsensitiveContains(query)
                || ($0.description?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var pastedTarget: GitHubCloneTarget? {
        guard let target = GitHubRepoReference.cloneTarget(from: search) else { return nil }
        if case .githubRepo(let fullName) = target,
           gitHub.isConnected,
           gitHub.repositories.contains(where: { $0.fullName.caseInsensitiveCompare(fullName) == .orderedSame }) {
            return nil
        }
        return target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: style == .rightPane ? 12 : 10) {
            if style == .rightPane {
                header
            }
            searchBarRow
            repositoryArea
            footer
        }
        .font(.callout)
        .padding(.horizontal, style == .rightPane ? 10 : 16)
        .padding(.vertical, style == .rightPane ? 6 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            searchFocused = true
        }
        .onExitCommand {
            if gitHub.cloningTarget == nil {
                onDismiss()
            }
        }
        .task {
            await gitHub.checkStatus(force: false)
            if gitHub.isConnected {
                await gitHub.loadRepositories()
            }
        }
        .onChange(of: gitHub.isConnected) { _, connected in
            if connected {
                Task { await gitHub.loadRepositories() }
            }
        }
        .onChange(of: search) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pastedTarget {
                selectedTarget = pastedTarget
            } else if trimmed.isEmpty {
                selectedTarget = nil
            } else {
                selectedTarget = filteredRepositories.first.map { .githubRepo($0.fullName) }
            }
        }
    }

    // MARK: - Subviews

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            SourceControlIcon(type: .github, size: 17)
                .foregroundStyle(Chrome.primaryText)

            VStack(alignment: .leading, spacing: 2) {
                Text("Clone from GitHub")
                    .font(.headline)
                    .foregroundStyle(Chrome.primaryText)
                Text("Pick a repository or paste a URL to open in Silica.")
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            }

            Spacer(minLength: 0)

            if gitHub.isConnected {
                refreshButton
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(Chrome.overlay(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(gitHub.cloningTarget != nil)
            .liquidGlassTooltip("Back to Recent Projects")
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await gitHub.loadRepositories(force: true) }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Chrome.secondaryText)
                .frame(width: 24, height: 24)
                .background(Chrome.overlay(0.06), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(gitHub.isLoadingRepositories)
        .liquidGlassTooltip("Refresh repositories")
    }

    private var searchBarRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)

                TextField("Search your repositories or paste a URL", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)

                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Chrome.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if style == .settingsInline && gitHub.isConnected {
                refreshButton
            }
        }
    }

    private var repositoryArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            if gitHub.isConnected {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if let pastedTarget {
                            repositoryRow(
                                target: pastedTarget,
                                title: "Clone \(pastedTarget.displayTitle)"
                            )
                        }

                        if gitHub.isLoadingRepositories && gitHub.repositories.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Loading your repositories…")
                                    .foregroundStyle(Chrome.secondaryText)
                            }
                            .padding(8)
                        }

                        ForEach(filteredRepositories) { repo in
                            repositoryRow(
                                target: .githubRepo(repo.fullName),
                                title: repo.fullName,
                                repository: repo
                            )
                        }

                        if filteredRepositories.isEmpty && pastedTarget == nil && !gitHub.isLoadingRepositories {
                            Text(gitHub.repositoriesError ?? "No repositories match.")
                                .foregroundStyle(gitHub.repositoriesError != nil ? .red : Chrome.secondaryText)
                                .padding(8)
                        }
                    }
                }
                .softVerticalScrollEdges()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                disconnectedSection
                if let pastedTarget {
                    repositoryRow(
                        target: pastedTarget,
                        title: "Clone \(pastedTarget.displayTitle)"
                    )
                }
                Spacer(minLength: 0)
            }

            if let cloneError {
                Text(verbatim: cloneError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var disconnectedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if gitHub.isChecking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking GitHub connection…")
                        .foregroundStyle(Chrome.secondaryText)
                }
            } else {
                HStack(spacing: 8) {
                    if gitHub.cliIsSignedIn {
                        Button("Use GitHub CLI login") {
                            Task { await gitHub.useGitHubCLI() }
                        }
                        .glassButtonStyle(prominent: true)
                    } else {
                        Button("Check GitHub CLI") {
                            Task { await gitHub.useGitHubCLI() }
                        }
                        .glassButtonStyle()
                    }

                    Button("Use a token…") {
                        withAnimation(.snappy(duration: 0.18)) {
                            showsTokenInput.toggle()
                        }
                    }
                    .glassButtonStyle()

                    Button("Open GitHub") {
                        if let url = URL(string: "https://github.com") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .glassButtonStyle()
                }
                .controlSize(style == .settingsInline ? .small : .regular)

                if !gitHub.cliIsSignedIn {
                    Text("Or run `gh auth login` in Terminal to list your repositories.")
                        .font(.caption)
                        .foregroundStyle(Chrome.secondaryText)
                }

                if showsTokenInput {
                    HStack(spacing: 8) {
                        SecureField("Personal access token", text: $tokenInput)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        Button("Connect") {
                            let value = tokenInput
                            Task {
                                await gitHub.connect(token: value)
                                if gitHub.isConnected {
                                    tokenInput = ""
                                    showsTokenInput = false
                                }
                            }
                        }
                        .glassButtonStyle()
                        .controlSize(style == .settingsInline ? .small : .regular)
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Button("Create a token on GitHub") {
                        if let url = URL(string: "https://github.com/settings/tokens/new?scopes=repo,read:org&description=Silica") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Chrome.accent)
                }

                if let err = gitHub.connectionError {
                    Text(verbatim: err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Text("You can also paste any repository URL above.")
                    .font(.subheadline)
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.top, 2)
            }
        }
        .task { await gitHub.refreshCLIStatus() }
    }

    private func repositoryRow(
        target: GitHubCloneTarget,
        title: String,
        repository: GitHubRepository? = nil
    ) -> some View {
        let isSelected = selectedTarget == target

        return HStack(spacing: 8) {
            if repository?.isPrivate == true {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)

                if let description = repository?.description, !description.isEmpty {
                    Text(verbatim: description)
                        .font(.caption)
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if let date = repository?.pushedAt {
                Text(date, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? Chrome.accent.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedTarget = target
            clone(target)
        }
        .onTapGesture {
            selectedTarget = target
        }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectedTarget = target }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if style == .rightPane {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clone into")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Chrome.primaryText)
                    Text(verbatim: (gitHub.cloneDirectoryPath as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Button("Change…") {
                    GitHubCloneDirectoryPicker.choose()
                }
                .glassButtonStyle()
                .controlSize(.small)
            }

            Spacer(minLength: 0)

            if style == .settingsInline {
                Button("Cancel") {
                    onDismiss()
                }
                .glassButtonStyle()
                .controlSize(.small)
                .disabled(gitHub.cloningTarget != nil)
            }

            Button {
                if let selectedTarget {
                    clone(selectedTarget)
                }
            } label: {
                HStack(spacing: 6) {
                    if gitHub.cloningTarget != nil {
                        ProgressView().controlSize(.small)
                    }
                    Text(gitHub.cloningTarget == nil ? "Clone" : "Cloning…")
                }
            }
            .glassButtonStyle(prominent: true)
            .controlSize(style == .settingsInline ? .small : .regular)
            .keyboardShortcut(.defaultAction)
            .disabled(selectedTarget == nil || gitHub.cloningTarget != nil)
        }
    }

    private func clone(_ target: GitHubCloneTarget) {
        guard gitHub.cloningTarget == nil else { return }
        cloneError = nil
        Task {
            do {
                let clonedURL = try await gitHub.clone(target)
                onCloned(target, clonedURL)
            } catch {
                cloneError = error.localizedDescription
            }
        }
    }
}
