import SwiftUI
import UniformTypeIdentifiers

/// Settings (⌘,), with sidebar layout, typography,
/// metrics, native switch toggles, and centered detail content.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general, fontsAndColors, editor, keybinds, sourceControl, about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: "General"
            case .fontsAndColors: "Fonts & Colors"
            case .editor: "Editor"
            case .keybinds: "Keybinds"
            case .sourceControl: "Git Controls"
            case .about: "About"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .fontsAndColors: "paintpalette"
            case .editor: "text.cursor"
            case .keybinds: "keyboard"
            case .sourceControl: "arrow.triangle.branch"
            case .about: "info.circle"
            }
        }

        var keywords: [String] {
            switch self {
            case .general: ["appearance", "theme", "dark", "light", "background", "translucent", "opaque", "glass", "restore", "tabs", "command line", "silica", "update", "terminal", "notifications", "logs", "diagnostics"]
            case .fontsAndColors: ["font", "size", "colors", "syntax", "theme", "sidebar", "family", "monospaced", "code"]
            case .editor: ["lines", "line numbers", "indent", "guides", "invisibles", "minimap", "wrap", "tab width", "spaces"]
            case .keybinds: ["keybinds", "keyboard", "shortcuts", "preset", "hotkeys", "bindings", "reset"]
            case .sourceControl: ["git", "github", "commit", "messages", "pull request", "branch", "clone", "controls"]
            case .about: ["version", "build", "license", "acknowledgements", "copyright", "sparkle", "ghostty"]
            }
        }
    }

    var onClose: (() -> Void)? = nil
    @AppStorage(SettingsView.paneKey) private var pane: Pane = .general
    @State private var search = ""
    @State private var activeToast: WorkspaceModel.Toast?
    @State private var toastTask: Task<Void, Never>?
    static let paneKey = "settingsTab"

    private var visiblePages: [Pane] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return Pane.allCases }
        return Pane.allCases.filter { page in
            page.title.localizedCaseInsensitiveContains(query)
                || page.keywords.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Sidebar navigation
            VStack(alignment: .leading, spacing: 0) {
                // Room for window traffic lights
                Color.clear
                    .frame(height: WorkspaceLayout.titleBarHeight)

                if let onClose {
                    SettingsNavRow(title: "Back", isSelected: false, action: onClose) {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .liquidGlassTooltip("Back to your editor")
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.top, 6)
                }

                SidebarSearchField(text: $search) {
                    if let first = visiblePages.first { pane = first }
                }
                .padding(.horizontal, Chrome.listInset)
                .padding(.top, onClose == nil ? 14 : 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(visiblePages) { item in
                            SettingsNavRow(
                                title: item.title,
                                isSelected: pane == item,
                                action: {
                                    withAnimation(Chrome.panelSlide) {
                                        pane = item
                                    }
                                }
                            ) {
                                Image(systemName: item.symbol)
                                    .resizable()
                                    .interpolation(.high)
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: Chrome.symbolSize, height: Chrome.symbolSize)
                                    .frame(width: Chrome.iconSize, height: Chrome.iconSize)
                            }
                            // Gap before About
                            .padding(.top, item == .about && search.isEmpty ? 14 : 0)
                        }

                        if visiblePages.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("No results")
                                    .font(.system(.body, weight: .semibold))
                                    .foregroundStyle(Chrome.primaryText.opacity(0.92))
                                Text("Try a setting or preference name.")
                                    .font(.system(.subheadline))
                                    .foregroundStyle(Chrome.secondaryText)
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, 14)
                        }
                    }
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.never)
            }
            .frame(width: 210)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.4))
            .onChange(of: visiblePages) { _, pages in
                guard !pages.isEmpty, !pages.contains(pane), let first = pages.first else { return }
                pane = first
            }

            Divider()
                .opacity(0.4)

            // Centered Settings Detail Pane
            ScrollView {
                VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
                    Text(verbatim: pane.title)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .accessibilityAddTraits(.isHeader)

                    detail
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 4)),
                            removal: .opacity
                        ))
                }
                .frame(maxWidth: Chrome.pageMaxWidth, alignment: .leading)
                .padding(.horizontal, Chrome.pagePadding)
                .frame(maxWidth: .infinity)
                .padding(.top, 28)
                .padding(.bottom, 48)
            }
            .scrollIndicators(.never)
            .id(pane)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.2))
        }
        .overlay(alignment: .bottomTrailing) {
            if let toast = activeToast {
                ToastCard(toast: toast) {
                    toastTask?.cancel()
                    withAnimation(.easeOut(duration: 0.2)) {
                        activeToast = nil
                    }
                }
                .padding(.trailing, 24)
                .padding(.bottom, 24)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .opacity
                ))
                .zIndex(9999)
            }
        }
        .animation(.easeOut(duration: 0.2), value: activeToast?.id)
        .onDisappear {
            toastTask?.cancel()
            toastTask = nil
        }
        .frame(minWidth: 640, idealWidth: 760, maxWidth: .infinity,
               minHeight: 480, idealHeight: 560, maxHeight: .infinity)
    }

    @ViewBuilder
    private var detail: some View {
        switch pane {
        case .general: GeneralSettingsPane().id(Pane.general)
        case .fontsAndColors: FontsAndColorsSettingsPane().id(Pane.fontsAndColors)
        case .editor: EditorSettingsPane().id(Pane.editor)
        case .keybinds: KeybindSettingsPane().id(Pane.keybinds)
        case .sourceControl: GitControlsSettingsPane(onShowToast: showToast).id(Pane.sourceControl)
        case .about: AboutSettingsView().id(Pane.about)
        }
    }

    private func showToast(_ toast: WorkspaceModel.Toast) {
        toastTask?.cancel()
        if toast.isFailure {
            if NSSound(named: "Basso")?.play() != true { NSSound.beep() }
        } else {
            if NSSound(named: "Glass")?.play() != true { NSSound.beep() }
        }
        activeToast = toast
        toastTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                activeToast = nil
            }
        }
    }
}

/// One row of the Settings page list:
/// 8pt continuous corner radius, 32pt height, and smooth hover fill.
struct SettingsNavRow<Icon: View>: View {
    static var iconSize: CGFloat { 15 }

    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let icon: Icon

    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let text = isSelected || isHovering ? Chrome.primaryText : Chrome.secondaryText
        Button(action: action) {
            HStack(spacing: 8) {
                icon
                    .frame(width: Chrome.iconSize, height: Chrome.iconSize)
                Text(verbatim: title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .foregroundStyle(text)
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { shape.fill(fill) }
            .contentShape(shape)
            .animation(Chrome.hover, value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var fill: Color {
        if isSelected { return Chrome.overlay(0.12) }
        if isHovering { return Chrome.overlay(0.06) }
        return .clear
    }
}

/// Appearance, how projects open and show their files, and update checks.
private struct GeneralSettingsPane: View {
    @Bindable private var settings = EditorSettings.shared
    @ObservedObject private var updater = AppUpdater.shared
    @State private var commandPath = CommandLineTool.installedPath
    @State private var isInstallingCommand = false

    private let commandHint = "Open a project from the terminal with “silica .”, or a file with “silica <file>”."

    var body: some View {
        VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
            ChromeSection(title: "Appearance") {
                ChromeCard {
                    ChromeRow(title: "Appearance", detail: "Overall color scheme of the application") {
                        Picker("Appearance", selection: $settings.appearance) {
                            Text("System").tag(EditorSettings.Appearance.system)
                            Text("Light").tag(EditorSettings.Appearance.light)
                            Text("Dark").tag(EditorSettings.Appearance.dark)
                        }
                        .labelsHidden()
                        .tabsPickerStyle()
                        .fixedSize()
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Window background", detail: "Translucent vibrancy or solid backdrop") {
                        Picker("Background", selection: $settings.windowBackground) {
                            Text("Translucent").tag(EditorSettings.WindowBackground.translucent)
                            Text("Opaque").tag(EditorSettings.WindowBackground.opaque)
                        }
                        .labelsHidden()
                        .tabsPickerStyle()
                        .fixedSize()
                    }
                    if #available(macOS 26.0, *) {
                        ChromeRowDivider()
                        ChromeRow(title: "Glass effect", detail: "Liquid Glass behind cards, tabs and buttons") {
                            SettingsSwitch(isOn: $settings.usesGlassEffect)
                        }
                    }
                }
            }

            ChromeSection(title: "Projects") {
                ChromeCard {
                    ChromeRow(title: "Restore open tabs", detail: "Reopen a project’s tabs where you left them") {
                        SettingsSwitch(isOn: $settings.restoresTabs)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Pin parent folders", detail: "Keep parent folders in view while scrolling the file tree") {
                        SettingsSwitch(isOn: $settings.pinsParentFolders)
                    }
                }
            }

            ChromeSection(
                title: "Command line",
                footer: commandPath == nil ? CommandLineTool.unavailableReason ?? commandHint : commandHint
            ) {
                ChromeCard {
                    ChromeRow(title: "“\(CommandLineTool.name)” command") {
                        if let commandPath {
                            Text(verbatim: "Installed in \((commandPath as NSString).deletingLastPathComponent)")
                                .font(.system(.subheadline))
                                .foregroundStyle(Chrome.secondaryText)
                        } else {
                            Button("Install") {
                                isInstallingCommand = true
                                Task {
                                    await CommandLineTool.install()
                                    commandPath = CommandLineTool.installedPath
                                    isInstallingCommand = false
                                }
                            }
                            .glassButtonStyle()
                            .controlSize(.small)
                            .disabled(isInstallingCommand || CommandLineTool.unavailableReason != nil)
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                commandPath = CommandLineTool.installedPath
            }

            ChromeSection(title: "Terminal & Notifications") {
                ChromeCard {
                    ChromeRow(
                        title: "Command notifications",
                        detail: "Show toast notifications when terminal commands finish or fail"
                    ) {
                        SettingsSwitch(isOn: $settings.terminalCommandNotifications)
                    }
                }
            }

            ChromeSection(
                title: "Diagnostics & Logs",
                footer: "Silica maintains low-overhead, rolling diagnostic logs automatically purged after 7 days."
            ) {
                ChromeCard {
                    ChromeRow(
                        title: "Reveal logs in Finder",
                        detail: "Inspect local application logs and crash traces"
                    ) {
                        Button("Reveal") {
                            AppLogger.revealLogInFinder()
                        }
                        .glassButtonStyle()
                        .controlSize(.small)
                    }
                    ChromeRowDivider()
                    ChromeRow(
                        title: "Export logs",
                        detail: "Save a snapshot of application diagnostics to a file"
                    ) {
                        Button("Export…") {
                            exportLogsPrompt()
                        }
                        .glassButtonStyle()
                        .controlSize(.small)
                    }
                }
            }

            ChromeSection(title: "Updates") {
                ChromeCard {
                    ChromeRow(title: "Check for updates automatically", detail: "Check for new versions once a day") {
                        SettingsSwitch(isOn: $updater.automaticallyChecksForUpdates)
                    }
                    ChromeRowDivider()
                    ChromeRow(
                        title: "Current version",
                        detail: "Version \(AppInfo.version) (\(AppInfo.build))"
                    ) {
                        Button("Check Now") { updater.checkForUpdates() }
                            .glassButtonStyle()
                            .controlSize(.small)
                            .disabled(!updater.canCheckForUpdates)
                    }
                }
            }
        }
    }

    private func exportLogsPrompt() {
        let savePanel = NSSavePanel()
        savePanel.title = "Export Silica Logs"
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        savePanel.nameFieldStringValue = "silica-\(timestamp).log"
        savePanel.canCreateDirectories = true
        savePanel.allowedContentTypes = [.plainText]

        guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else { return }
        try? AppLogger.exportLogs(to: destinationURL)
    }
}

/// Editor font and syntax colors, with a live sample, and the sidebar's font size.
private struct FontsAndColorsSettingsPane: View {
    @Bindable private var settings = EditorSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
            ChromeSection(title: "Font") {
                ChromeCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(highlightedSample)
                            .font(Font(settings.editorFont(ofSize: settings.fontSize)))
                            .lineLimit(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.8))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Chrome.overlay(0.08), lineWidth: 0.5)
                            )
                    }
                    .padding(14)

                    ChromeRowDivider()

                    ChromeRow(title: "Font family") {
                        Picker("Font", selection: fontFamily) {
                            Text("SF Mono (System)").tag("")
                            Divider()
                            ForEach(EditorSettings.monospacedFamilies, id: \.self) { family in
                                Text(family).tag(family)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }

                    ChromeRowDivider()

                    ChromeRow(title: "Size") {
                        HStack(spacing: 8) {
                            Text(verbatim: "\(Int(settings.fontSize)) pt")
                                .monospacedDigit()
                                .font(.system(.body))
                                .foregroundStyle(Chrome.secondaryText)
                            Stepper("Size", value: fontSize, in: EditorSettings.fontSizeRange, step: 1)
                                .labelsHidden()
                        }
                    }
                }
            }

            ChromeSection(title: "Sidebar") {
                ChromeCard {
                    ChromeRow(title: "Font size") {
                        HStack(spacing: 8) {
                            Text(verbatim: "\(Int(settings.sidebarFontSize)) pt")
                                .monospacedDigit()
                                .font(.system(.body))
                                .foregroundStyle(Chrome.secondaryText)
                            Stepper("Sidebar size", value: $settings.sidebarFontSize,
                                    in: EditorSettings.sidebarFontSizeRange, step: 1)
                                .labelsHidden()
                        }
                    }
                }
            }

            ChromeSection(title: "Colors") {
                ChromeCard {
                    ChromeRow(title: "Syntax colors") {
                        Picker("Syntax colors", selection: $settings.syntaxTheme) {
                            ForEach(SyntaxTheme.allCases) { theme in
                                Text(theme.name).tag(theme)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
    }

    private var sample: String {
        let indent = String(repeating: " ", count: settings.tabWidth)
        return "// Says hello.\nfunc greet(_ name: String) -> String {\n"
            + indent + "let count = 2\n"
            + indent + "return \"Hello, \\(name)!\"\n}"
    }

    private var highlightedSample: AttributedString {
        let text = sample
        var result = AttributedString(text)
        let theme = settings.syntaxTheme
        for token in SyntaxLanguage.swift.tokenizer.tokenize(text as NSString) {
            guard let range = Range(token.range, in: result) else { continue }
            result[range].foregroundColor = Color(nsColor: theme.color(for: token.kind))
        }
        return result
    }

    private var fontFamily: Binding<String> {
        Binding(
            get: { settings.fontFamily ?? "" },
            set: { settings.fontFamily = $0.isEmpty ? nil : $0 }
        )
    }

    private var fontSize: Binding<CGFloat> {
        Binding(
            get: { settings.fontSize },
            set: { settings.setFontSize($0) }
        )
    }
}

/// What the editor shows beside the text, and indentation for new files.
private struct EditorSettingsPane: View {
    @Bindable private var settings = EditorSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
            ChromeSection(title: "Display") {
                ChromeCard {
                    ChromeRow(title: "Show line numbers", detail: "Display line numbers in the editor gutter") {
                        SettingsSwitch(isOn: $settings.showsLineNumbers)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Show indent guides", detail: "Draw vertical indentation guide lines") {
                        SettingsSwitch(isOn: $settings.showsIndentGuides)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Show minimap", detail: "High-level file overview down the editor’s right edge") {
                        SettingsSwitch(isOn: $settings.showsMinimap)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Show invisible characters", detail: "Draw faint marks for spaces, tabs, and line endings") {
                        SettingsSwitch(isOn: $settings.showsInvisibles)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Wrap long lines", detail: "Wrap lines to editor width instead of scrolling sideways") {
                        SettingsSwitch(isOn: $settings.wrapsLines)
                    }
                }
            }

            ChromeSection(title: "Saving") {
                ChromeCard {
                    ChromeRow(title: "Auto-save on edit", detail: "Automatically save files after typing changes") {
                        SettingsSwitch(isOn: $settings.autoSaveOnEdit)
                    }
                }
            }

            ChromeSection(title: "Indentation", footer: "Files that are already indented keep their own style.") {
                ChromeCard {
                    ChromeRow(title: "Tab width") {
                        Picker("Tab width", selection: $settings.tabWidth) {
                            ForEach(EditorSettings.tabWidths, id: \.self) { width in
                                Text("\(width) spaces").tag(width)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Indent new files with") {
                        Picker("Indent new files with", selection: $settings.indentsWithTabs) {
                            Text("Spaces").tag(false)
                            Text("Tabs").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
    }
}

/// Git Controls preferences: GitHub connection and git integration matching droppy-code.
private struct GitControlsSettingsPane: View {
    let onShowToast: (WorkspaceModel.Toast) -> Void

    @Bindable private var settings = EditorSettings.shared
    private var gitHub = GitHubProfileCache.shared
    @State private var gitVersion: String = ""
    @State private var isShowingClone = false
    @State private var showsTokenInput = false
    @State private var tokenInput = ""

    @Environment(\.openWindow) private var openWindow

    private let inlineCloneHeight: CGFloat = 336

    var body: some View {
        VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
            // 1. GitHub Section
            ChromeSection(title: "GitHub") {
                ChromeCard {
                    if let user = gitHub.user {
                        HStack(spacing: 12) {
                            CachedAvatarView(
                                url: gitHub.avatarURL ?? URL(string: "https://github.com/\(user).png?size=96"),
                                fallbackText: String(user.prefix(1)).uppercased(),
                                fallbackColor: .accentColor
                            )
                            .frame(width: 32, height: 32)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(gitHub.displayName ?? user)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Chrome.primaryText)
                                Text(accountDetail(user: user))
                                    .font(.subheadline)
                                    .foregroundStyle(Chrome.secondaryText)
                            }

                            Spacer(minLength: 12)

                            Button("Refresh") {
                                Task { await gitHub.checkStatus(force: true) }
                            }
                            .glassButtonStyle()
                            .controlSize(.small)

                            Button("Disconnect") {
                                gitHub.disconnect()
                            }
                            .glassButtonStyle()
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    } else if gitHub.isChecking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Checking GitHub connection…").foregroundStyle(Chrome.secondaryText)
                        }
                        .padding(16)
                    } else {
                        ChromeRow(title: "Connect GitHub", detail: "Clone your repositories and let Silica push and open pull requests.") {
                            Button("Open GitHub") {
                                if let url = URL(string: "https://github.com") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .glassButtonStyle()
                            .controlSize(.small)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Log in with GitHub CLI in terminal: `gh auth login`")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Chrome.secondaryText)

                            HStack(spacing: 8) {
                                Button(gitHub.cliIsSignedIn ? "Use GitHub CLI login" : "Check Status") {
                                    Task { await gitHub.useGitHubCLI() }
                                }
                                .glassButtonStyle()
                                .controlSize(.small)

                                Button("Use a token…") {
                                    withAnimation(.snappy(duration: 0.18)) {
                                        showsTokenInput.toggle()
                                    }
                                }
                                .glassButtonStyle()
                                .controlSize(.small)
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
                                    .controlSize(.small)
                                    .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }

                            if let err = gitHub.connectionError {
                                Text(verbatim: err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 11)
                    }

                    ChromeRowDivider()

                    ChromeRow(title: "Clone a repository", detail: "Clone one of your repositories or paste a URL and open in Silica.") {
                        Button(isShowingClone ? "Close" : "Clone…") {
                            withAnimation(Chrome.cloneMorph) {
                                isShowingClone.toggle()
                            }
                        }
                        .glassButtonStyle()
                        .controlSize(.small)
                        .disabled(gitHub.cloningTarget != nil)
                    }

                    if isShowingClone {
                        VStack(spacing: 0) {
                            ChromeRowDivider()
                            GitHubCloneView(
                                style: .settingsInline,
                                onDismiss: {
                                    withAnimation(Chrome.cloneMorph) {
                                        isShowingClone = false
                                    }
                                },
                                onCloned: { target, clonedURL in
                                    withAnimation(Chrome.cloneMorph) {
                                        isShowingClone = false
                                    }
                                    let toast = WorkspaceModel.Toast(
                                        title: "Repository Cloned",
                                        message: "Cloned \(target.repositoryName) into \((gitHub.cloneDirectoryPath as NSString).abbreviatingWithTildeInPath)",
                                        isFailure: false
                                    )
                                    onShowToast(toast)
                                    ProjectOpener(openWindow: openWindow).open(url: clonedURL, toast: toast)
                                }
                            )
                            .frame(height: inlineCloneHeight)
                        }
                        .transition(VerticalMorphTransition(targetHeight: inlineCloneHeight + 1))
                    }

                    ChromeRowDivider()

                    ChromeRow(title: "Clone into", detail: (gitHub.cloneDirectoryPath as NSString).abbreviatingWithTildeInPath) {
                        Button("Change…") {
                            GitHubCloneDirectoryPicker.choose()
                        }
                        .glassButtonStyle()
                        .controlSize(.small)
                    }
                }
                .animation(Chrome.cloneMorph, value: isShowingClone)
            }

            // 2. Git Integration
            ChromeSection(title: "Git Integration") {
                ChromeCard {
                    ChromeRow(
                        title: "Git Version",
                        detail: gitVersion.isEmpty ? "Checking system git…" : gitVersion
                    ) {
                        EmptyView()
                    }
                    ChromeRowDivider()
                    ChromeRow(
                        title: "Pull requests",
                        detail: "Opened with GitHub CLI (gh) or GitLab CLI (glab) from your PATH."
                    ) {
                        EmptyView()
                    }
                }
            }
        }
        .animation(Chrome.cloneMorph, value: isShowingClone)
        .task {
            await loadGitVersion()
            await gitHub.checkStatus(force: false)
        }
    }

    private func accountDetail(user: String) -> String {
        switch gitHub.tokenSource {
        case .token: return "@\(user), saved in your Keychain"
        case .githubCLI, nil: return "@\(user), using the GitHub CLI login"
        }
    }

    private func loadGitVersion() async {
        let res = await GitRunner.shared.run(arguments: ["--version"], in: URL(filePath: RealHome.path))
        guard !Task.isCancelled else { return }
        gitVersion = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct VerticalMorphTransition: Transition {
    let targetHeight: CGFloat

    static var properties: TransitionProperties {
        TransitionProperties(hasMotion: true)
    }

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .frame(height: phase.isIdentity ? targetHeight : 0, alignment: .top)
            .opacity(phase.isIdentity ? 1 : 0)
            .clipped()
    }
}

// MARK: - Keybinds

/// Keybind configuration, preset switching, and keystroke recording.
private struct KeybindSettingsPane: View {
    @Bindable private var keybinds = KeybindSettings.shared
    @State private var recording: ConfigKeyCommand?
    @State private var restoreError: String?
    /// A preset chosen while some keybinds are custom, waiting for the user to confirm
    /// that switching drops them.
    @State private var pendingPreset: KeybindFile?

    /// The active preset, and whether keybinds have been changed on top of it.
    private var presetLabel: String {
        let title = keybinds.activePreset.title
        return keybinds.hasCustomKeybinds ? "\(title) (Custom)" : title
    }

    /// Switches presets, asking first if that would drop custom keybinds.
    private var presetSelection: Binding<KeybindFile.ID> {
        Binding {
            keybinds.activePresetId
        } set: { id in
            guard id != keybinds.activePresetId,
                  let preset = keybinds.presets.first(where: { $0.id == id }) else { return }
            if keybinds.hasCustomKeybinds {
                pendingPreset = preset
            } else {
                try? keybinds.setActivePreset(id: id)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
            ChromeSection(title: "Preset") {
                ChromeCard {
                    ChromeRow(title: "Preset", detail: "Base shortcut layout for editor, sidebar, and panes") {
                        Menu(presetLabel) {
                            // A picker, so the active preset has a checkmark.
                            Picker("Preset", selection: presetSelection) {
                                ForEach(keybinds.presets) { preset in
                                    Text(preset.title).tag(preset.id)
                                }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                        .fixedSize()
                    }
                }
            }

            ChromeSection(title: "Configurable") {
                ChromeCard {
                    ForEach(Array(ConfigKeyCommand.allCases.enumerated()), id: \.element.id) { index, command in
                        if index > 0 { ChromeRowDivider() }
                        ChromeRow(title: keybinds.title(for: command)) {
                            HStack(spacing: 8) {
                                if let clash = keybinds.layoutClash(for: command) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .liquidGlassTooltip("Same keystroke as \(clash) on this keyboard layout")
                                        .accessibilityLabel("Same keystroke as \(clash) on this keyboard layout")
                                }

                                if !keybinds.isDefaultKeybind(for: command) {
                                    Button {
                                        do {
                                            try keybinds.setKeybind(nil, for: command)
                                        } catch {
                                            restoreError = error.localizedDescription
                                        }
                                    } label: {
                                        Image(systemName: "arrow.counterclockwise")
                                    }
                                    .glassButtonStyle()
                                    .controlSize(.small)
                                    .liquidGlassTooltip("Restore Default")
                                    .accessibilityLabel("Restore Default for \(keybinds.title(for: command))")
                                }

                                Button(keybinds.keybind(for: command).displayName) {
                                    recording = command
                                }
                                .glassButtonStyle()
                                .controlSize(.small)
                            }
                        }
                    }

                    ChromeRowDivider()

                    ChromeRow(
                        title: "Custom keybinds",
                        detail: keybinds.hasCustomKeybinds
                            ? "\(keybinds.customKeybindCount) customized on top of \(keybinds.activePreset.title)"
                            : "Using preset defaults"
                    ) {
                        Button("Restore Defaults") {
                            keybinds.reset()
                        }
                        .glassButtonStyle()
                        .controlSize(.small)
                        .disabled(!keybinds.hasCustomKeybinds)
                    }
                }
            }

            ChromeSection(title: "Fixed") {
                ChromeCard {
                    ForEach(Array(FixedKeyCommand.allCases.enumerated()), id: \.element.id) { index, command in
                        if index > 0 { ChromeRowDivider() }
                        fixedRow(keybinds.title(for: command), keybinds.keybind(for: command))
                    }
                }
            }

            ChromeSection(title: "Reserved") {
                ChromeCard {
                    ForEach(Array(SystemKeyCommand.allCases.enumerated()), id: \.element.id) { index, command in
                        if index > 0 { ChromeRowDivider() }
                        fixedRow(command.title, command.keybind)
                    }
                }
            }
        }
        .sheet(item: $recording) {
            KeybindRecorderView(
                command: $0,
                keybinds: keybinds
            )
        }
        .alert(
            pendingPreset.map { "Switch to the \($0.title) Preset?" } ?? "",
            isPresented: Binding(get: { pendingPreset != nil }, set: { if !$0 { pendingPreset = nil } }),
            presenting: pendingPreset
        ) { preset in
            Button("Switch", role: .destructive) {
                try? keybinds.setActivePreset(id: preset.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(keybinds.customKeybindCount == 1
                 ? "Your custom keybind will be replaced by the preset’s."
                 : "Your \(keybinds.customKeybindCount) custom keybinds will be replaced by the preset’s.")
        }
        .alert(
            "Can’t Restore the Default Keybind",
            isPresented: Binding(get: { restoreError != nil }, set: { if !$0 { restoreError = nil } }),
            presenting: restoreError
        ) { _ in
            Button("OK") {}
        } message: { message in
            Text("\(message) Change that command’s keybind first.")
        }
    }

    private func fixedRow(_ title: String, _ keybind: Keybind) -> some View {
        ChromeRow(title: title) {
            Text(verbatim: keybind.displayName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Chrome.overlay(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Chrome.overlay(0.1), lineWidth: 0.5)
                )
        }
    }
}

private struct KeybindRecorderView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var eventMonitor: Any?
    @State private var errorMessage: String?
    /// The sheet's window. Only keys typed there are recorded; the project windows stay
    /// usable while the sheet is open.
    @State private var window: NSWindow?

    let command: ConfigKeyCommand
    let keybinds: KeybindSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record Keybind")
                .font(.headline)

            Text("Press a key combination for “\(keybinds.title(for: command))”, or Esc to cancel.")
                .foregroundStyle(.secondary)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .glassButtonStyle()
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(WindowReader { newWindow in
            window = newWindow
            if let newWindow { keybinds.recorderWindow = newWindow }
        })
        .onAppear(perform: startEventMonitor)
        .onDisappear(perform: stopEventMonitor)
    }

    private func startEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            record($0)
        }
    }

    private func stopEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        eventMonitor = nil
        if keybinds.isRecorderWindow(window) { keybinds.recorderWindow = nil }
    }

    private func record(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags.isEmpty, event.keyCode == 53 { // Esc
            dismiss()
            return nil
        }
        guard let keybind = Keybind(event: event) else {
            errorMessage = "Keybind must contain ⌘, ⌥ or ⌃, and a valid key."
            return nil
        }

        do {
            try keybinds.setKeybind(keybind, for: command)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }

        // Prevent the captured shortcut from invoking
        // a menu command while recording.
        return nil
    }
}

/// Reports the window its view is in, and nil when the view leaves it.
private struct WindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let onChange: (NSWindow?) -> Void

        init(onChange: @escaping (NSWindow?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        /// A turn later: this can be reached during a SwiftUI update, where changing
        /// the recorder's state isn't allowed.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            DispatchQueue.main.async { [onChange] in onChange(window) }
        }
    }
}

