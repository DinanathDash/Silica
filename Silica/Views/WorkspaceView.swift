import AppKit
import SwiftUI

/// Window root for a workspace: resolves the project bookmark, or shows an empty workspace window (⇧⌘N).
struct WorkspaceWindow: View {
    let target: WorkspaceTarget?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismiss) private var dismiss
    @State private var workspace: WorkspaceModel?
    @State private var emptyController: EmptyWindowController?
    @State private var errorMessage: String?

    @MainActor private static var openCount = 0

    var body: some View {
        Group {
            if let workspace {
                WorkspaceView(workspace: workspace)
            } else if let emptyController {
                EmptyWorkspaceView(
                    controller: emptyController,
                    onOpenInPlace: { projectID, url in
                        openProjectInPlace(projectID: projectID, url: url)
                    }
                )
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Can’t Open Project", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Open Project…") { ProjectOpener(openWindow: openWindow).chooseAndOpen() }
                        .glassButtonStyle(prominent: true)
                }
                .frame(minWidth: 500, minHeight: 360)
            } else {
                // Must be a real view: onAppear doesn't fire on an empty Group.
                ProgressView()
                    .frame(minWidth: 500, minHeight: 360)
            }
        }
        .background(WorkspaceWindowConfigurator(target: target))
        .onAppear {
            ExternalOpener.shared.openWindow = openWindow
            Self.openCount += 1
            dismissWindow(id: WindowID.welcome)
            load()
        }
        .onDisappear {
            if let workspace, KeyWorkspace.shared.current === workspace {
                KeyWorkspace.shared.current = nil
            }
            if let emptyController, KeyEmptyWindow.shared.current === emptyController {
                KeyEmptyWindow.shared.current = nil
            }
            if let workspace { ExternalOpener.shared.workspaceDidClose(workspace) }
            workspace?.close()
            Self.openCount -= 1
            if Self.openCount == 0 {
                openWindow(id: WindowID.welcome)
            }
        }
    }

    private func load() {
        guard workspace == nil else { return }
        guard let target else {
            // Defer dismissal until AppKit finishes ordering in the window to avoid an AppKit exception.
            DispatchQueue.main.async { dismiss() }
            return
        }
        switch target {
        case .project(let projectID):
            do {
                let url = try RecentProjectsStore.shared.resolveURL(for: projectID)
                let workspace = WorkspaceModel(rootURL: url)
                self.workspace = workspace
                ExternalOpener.shared.workspaceDidOpen(workspace, projectID: projectID)
            } catch {
                errorMessage = error.localizedDescription
            }
        case .empty:
            if emptyController == nil {
                emptyController = EmptyWindowController()
            }
        }
    }

    private func openProjectInPlace(projectID: RecentProject.ID, url: URL) {
        if let existing = ExternalOpener.shared.openWorkspace(forProjectURL: url) {
            existing.window?.makeKeyAndOrderFront(nil)
            dismiss()
            return
        }
        let resolvedURL = (try? RecentProjectsStore.shared.resolveURL(for: projectID)) ?? url
        let newWorkspace = WorkspaceModel(rootURL: resolvedURL)
        if let emptyController, KeyEmptyWindow.shared.current === emptyController {
            KeyEmptyWindow.shared.current = nil
        }
        emptyController = nil
        workspace = newWorkspace
        ExternalOpener.shared.workspaceDidOpen(newWorkspace, projectID: projectID)
    }
}

enum WorkspaceLayout {
    /// Height of the title bar row that holds the traffic lights and the tabs.
    static let titleBarHeight: CGFloat = 36
    /// Room for the traffic lights when the sidebar is hidden.
    static let trafficLightsWidth: CGFloat = 78
    /// Smallest corner radius of the editor card; corners near the window's are concentric with it.
    static let cardCornerRadius: CGFloat = 10
    static let cardInset: CGFloat = 6
    /// How much of the sidebar list's built-in top inset to hide.
    static let sidebarListTopTrim: CGFloat = 8
    static let sidebarWidthRange: ClosedRange<Double> = 220...480
    static let sourceControlWidthRange: ClosedRange<Double> = 290...540
    static let sourceControlCollapseThreshold: Double = 290
    static let sourceControlDefaultWidth: Double = 310
    static let editorMinWidth: CGFloat = 420
    /// Fits the narrowest sidebar beside the narrowest editor.
    static let windowMinWidth: CGFloat = sidebarWidthRange.lowerBound + editorMinWidth
    static let terminalHeightRange: ClosedRange<Double> = 100...1200
    /// What the terminal card leaves of the editor card at the least.
    static let minimumEditorHeight: CGFloat = 120
    /// The least a pane of a split editor keeps: its tab row and a few lines under it.
    static let paneMinimumSize = CGSize(width: 220, height: titleBarHeight + minimumEditorHeight)
    /// Between two panes: the card inset side by side, as between the editor and the
    /// terminal. One above another has the lower one's tab row between the cards.
    static let paneSpacing = PaneLayout.Spacing(horizontal: cardInset, vertical: 0)
    /// How panes come, go and change size when one is opened, closed or evened out:
    /// a spring without bounce, so the cards glide to their places.
    static let paneAnimation = Animation.smooth(duration: 0.3)
}

struct WorkspaceView: View {
    @Bindable var workspace: WorkspaceModel
    @AppStorage("sidebarWidth") private var sidebarWidth: Double = 260
    @AppStorage("sourceControlWidth") private var sourceControlWidth: Double = WorkspaceLayout.sourceControlDefaultWidth
    @State private var dragStartWidth: Double?
    @State private var dragStartSourceControlWidth: Double?
    @State private var windowWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            if workspace.isSidebarVisible {
                FileTreeView(workspace: workspace)
                    .frame(width: shownSidebarWidth)
                    .overlay(alignment: .trailing) { resizeHandle }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            EditorArea(workspace: workspace)
            if workspace.isSourceControlVisible {
                HStack(spacing: 0) {
                    sourceControlResizeHandle
                    SourceControlView(workspace: workspace, model: workspace.sourceControl)
                        .padding(.top, 4)
                        .padding(.trailing, max(0, WorkspaceLayout.cardInset - 2))
                        .padding(.bottom, WorkspaceLayout.cardInset)
                        .frame(width: shownSourceControlWidth)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .opacity(workspace.isSettingsVisible ? 0 : 1)
        .allowsHitTesting(!workspace.isSettingsVisible)
        .accessibilityHidden(workspace.isSettingsVisible)
        .overlay {
            if workspace.isSettingsVisible {
                SettingsView(onClose: { workspace.hideSettings() })
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.98).combined(with: .opacity),
                        removal: .scale(scale: 0.98).combined(with: .opacity)
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .animation(Chrome.panelSlide, value: workspace.isSettingsVisible)
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if workspace.isQuickOpenVisible {
                QuickOpenOverlay(workspace: workspace)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let toast = workspace.activeToast {
                ToastCard(toast: toast) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        workspace.activeToast = nil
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
        .frame(minWidth: WorkspaceLayout.windowMinWidth, minHeight: 400)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            windowWidth = newWidth
            if workspace.isSourceControlVisible && newWidth > 0 {
                let maxAvailable = newWidth - WorkspaceLayout.editorMinWidth - (workspace.isSidebarVisible ? shownSidebarWidth : 0)
                if maxAvailable < WorkspaceLayout.sourceControlCollapseThreshold {
                    workspace.hideSourceControl()
                }
            }
        }
        .containerBackground(for: .window) {
            WindowBackgroundView()
        }
        .navigationTitle(workspace.name)
        .background(KeyWindowTracker(workspace: workspace))
        .background(UnsavedChangesGuard(workspace: workspace, hasUnsavedChanges: workspace.hasUnsavedChanges))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.refresh()
        }
    }

    /// The widest the sidebar can be while the editor keeps its minimum width.
    private var widestSidebar: Double {
        let range = WorkspaceLayout.sidebarWidthRange
        // Before the first layout pass there's no width to go by.
        guard windowWidth > 0 else { return range.upperBound }
        return min(max(windowWidth - WorkspaceLayout.editorMinWidth, range.lowerBound), range.upperBound)
    }

    /// The stored width, narrowed while the window is too small for it. The stored
    /// width is kept, so the sidebar grows back when the window does.
    private var shownSidebarWidth: Double {
        min(max(sidebarWidth, WorkspaceLayout.sidebarWidthRange.lowerBound), widestSidebar)
    }

    /// Invisible strip on the sidebar's trailing edge that resizes it.
    private var resizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(.rect)
            .offset(x: 4)
            .pointerStyle(.frameResize(position: .trailing))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? shownSidebarWidth
                        dragStartWidth = start
                        let proposed = start + value.translation.width
                        if proposed < WorkspaceLayout.sidebarWidthRange.lowerBound - 40 {
                            workspace.toggleSidebar()
                            dragStartWidth = nil
                            sidebarWidth = max(start, WorkspaceLayout.sidebarWidthRange.lowerBound)
                            return
                        }
                        sidebarWidth = min(max(proposed, WorkspaceLayout.sidebarWidthRange.lowerBound), widestSidebar)
                    }
                    .onEnded { value in
                        if let start = dragStartWidth {
                            let proposed = start + value.translation.width
                            if proposed < WorkspaceLayout.sidebarWidthRange.lowerBound - 40 {
                                workspace.toggleSidebar()
                                sidebarWidth = max(start, WorkspaceLayout.sidebarWidthRange.lowerBound)
                            }
                        }
                        dragStartWidth = nil
                    }
            )
    }

    /// The clamped width of the right-side source control sidebar.
    private var shownSourceControlWidth: Double {
        let range = WorkspaceLayout.sourceControlWidthRange
        guard windowWidth > 0 else { return max(sourceControlWidth, range.lowerBound) }
        let maxAvailable = max(windowWidth - WorkspaceLayout.editorMinWidth - (workspace.isSidebarVisible ? shownSidebarWidth : 0), range.lowerBound)
        return min(max(sourceControlWidth, range.lowerBound), min(maxAvailable, range.upperBound))
    }

    /// Resize handle for the source control sidebar on its leading edge.
    private var sourceControlResizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(.rect)
            .offset(x: -4)
            .pointerStyle(.frameResize(position: .leading))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartSourceControlWidth ?? shownSourceControlWidth
                        dragStartSourceControlWidth = start
                        let proposed = start - value.translation.width
                        if proposed < WorkspaceLayout.sourceControlCollapseThreshold {
                            workspace.hideSourceControl()
                            dragStartSourceControlWidth = nil
                            sourceControlWidth = max(start, WorkspaceLayout.sourceControlDefaultWidth)
                            return
                        }
                        sourceControlWidth = min(max(proposed, WorkspaceLayout.sourceControlWidthRange.lowerBound), WorkspaceLayout.sourceControlWidthRange.upperBound)
                    }
                    .onEnded { value in
                        if let start = dragStartSourceControlWidth {
                            let proposed = start - value.translation.width
                            if proposed < WorkspaceLayout.sourceControlCollapseThreshold {
                                workspace.hideSourceControl()
                                sourceControlWidth = max(start, WorkspaceLayout.sourceControlDefaultWidth)
                            }
                        }
                        dragStartSourceControlWidth = nil
                    }
            )
    }
}

struct SidebarToggleButton: View {
    let workspace: WorkspaceModel

    var body: some View {
        Button {
            workspace.toggleSidebar()
        } label: {
            Image(systemName: "sidebar.left")
        }
        // Same icon style as the Collapse and Search buttons in the sidebar header.
        .buttonStyle(.titleBarIcon)
        .foregroundStyle(.secondary)
        .liquidGlassTooltip(KeybindSettings.shared.help(workspace.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar", for: .toggleSidebar))
    }
}

/// A plain icon button for the title bar row that shows a soft rounded fill under
/// the pointer, darker while pressed, like the toolbar buttons of system apps.
struct TitleBarIconButtonStyle: ButtonStyle {
    /// The size of the button and of the fill under the pointer.
    var size = CGSize(width: 26, height: 22)
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        IconLabel(configuration: configuration, size: size, cornerRadius: cornerRadius)
    }

    private struct IconLabel: View {
        let configuration: Configuration
        let size: CGSize
        let cornerRadius: CGFloat
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: size.width, height: size.height)
                .background(
                    Color.primary.opacity(configuration.isPressed ? 0.14 : isHovering ? 0.08 : 0),
                    in: .rect(cornerRadius: cornerRadius, style: .continuous)
                )
                .contentShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovering = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovering)
        }
    }
}

extension ButtonStyle where Self == TitleBarIconButtonStyle {
    static var titleBarIcon: TitleBarIconButtonStyle { TitleBarIconButtonStyle() }

    /// The same, at the size of the status bar's text.
    static var statusBarIcon: TitleBarIconButtonStyle {
        TitleBarIconButtonStyle(size: CGSize(width: 22, height: 18), cornerRadius: 5)
    }
}

/// Floating notification toast matching droppy-code ToastCard
struct ToastCard: View {
    let toast: WorkspaceModel.Toast
    var onDismiss: () -> Void

    private var iconName: String {
        if toast.isFailure {
            return "xmark.circle.fill"
        }
        let text = (toast.title ?? toast.message).lowercased()
        if text.contains("fail") || text.contains("error") {
            return "xmark.circle.fill"
        } else if text.contains("finish") || text.contains("success") || text.contains("complete") {
            return "checkmark.circle.fill"
        }
        return "info.circle.fill"
    }

    private var iconColor: Color {
        toast.isFailure ? .red : .green
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 20, height: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if let title = toast.title {
                    Text(verbatim: title)
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(verbatim: toast.message)
                    .font(.system(.callout))
                    .foregroundStyle(toast.title != nil ? Color.secondary : Color.primary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 320)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onDismiss)
    }
}

/// Empty workspace window opened by Cmd+Shift+N: blank sidebar on the left and welcome options in the center.
struct EmptyWorkspaceView: View {
    @Bindable var controller: EmptyWindowController
    let onOpenInPlace: (RecentProject.ID, URL) -> Void

    @Environment(\.openWindow) private var openWindow
    @AppStorage("sidebarWidth") private var sidebarWidth: Double = 260
    @State private var dragStartWidth: Double?
    @State private var windowWidth: CGFloat = 0

    private var opener: ProjectOpener { ProjectOpener(openWindow: openWindow) }

    var body: some View {
        HStack(spacing: 0) {
            if controller.isSidebarVisible {
                blankSidebar
                    .frame(width: shownSidebarWidth)
                    .overlay(alignment: .trailing) { resizeHandle }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            editorCardArea
        }
        .opacity(controller.isSettingsVisible ? 0 : 1)
        .allowsHitTesting(!controller.isSettingsVisible)
        .accessibilityHidden(controller.isSettingsVisible)
        .overlay {
            if controller.isSettingsVisible {
                SettingsView(onClose: { controller.hideSettings() })
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.98).combined(with: .opacity),
                        removal: .scale(scale: 0.98).combined(with: .opacity)
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .animation(Chrome.panelSlide, value: controller.isSettingsVisible)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: WorkspaceLayout.windowMinWidth, minHeight: 400)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        .containerBackground(for: .window) {
            WindowBackgroundView()
        }
        .navigationTitle("Silica")
        .background(EmptyWindowTracker(controller: controller))
        .onAppear {
            controller.onOpenProject = onOpenInPlace
        }
    }

    private var blankSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 8)
                Button {
                    controller.toggleSidebar()
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(.titleBarIcon)
                .foregroundStyle(.secondary)
                .liquidGlassTooltip(KeybindSettings.shared.help("Hide Sidebar", for: .toggleSidebar))
            }
            .frame(height: WorkspaceLayout.titleBarHeight)
            .padding(.leading, controller.isFullScreen ? 12 : WorkspaceLayout.trafficLightsWidth)
            .padding(.trailing, 4)
            .animation(.smooth(duration: 0.25), value: controller.isFullScreen)

            Spacer(minLength: 0)
        }
    }

    private var editorCardArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !controller.isSidebarVisible {
                    Color.clear.frame(width: controller.isFullScreen ? 12 : WorkspaceLayout.trafficLightsWidth)
                        .animation(.smooth(duration: 0.25), value: controller.isFullScreen)
                    Button {
                        controller.toggleSidebar()
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .buttonStyle(.titleBarIcon)
                    .foregroundStyle(.secondary)
                    .liquidGlassTooltip(KeybindSettings.shared.help("Show Sidebar", for: .toggleSidebar))
                }

                Spacer(minLength: 0)

                Button {
                    controller.toggleSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.titleBarIcon)
                .foregroundStyle(controller.isSettingsVisible ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .liquidGlassTooltip(KeybindSettings.shared.help("Settings", for: .settings))
                .padding(.trailing, WorkspaceLayout.cardInset + 4)
            }
            .frame(height: WorkspaceLayout.titleBarHeight)
            .zIndex(100)

            WelcomeContentView(
                onChooseProject: { opener.chooseAndOpen() },
                onOpenRecent: { opener.open($0) },
                onOpenClonedURL: { opener.open(url: $0) },
                onDropURL: { url in
                    ExternalOpener.shared.openWindow = openWindow
                    ExternalOpener.shared.open([url])
                },
                dropCornerRadius: WorkspaceLayout.cardCornerRadius,
                centeredInContainer: true
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .workspaceCard()
            .padding(.leading, controller.isSidebarVisible ? 0 : WorkspaceLayout.cardInset)
            .padding(.trailing, WorkspaceLayout.cardInset)
            .padding(.bottom, WorkspaceLayout.cardInset)
        }
        .frame(minWidth: WorkspaceLayout.editorMinWidth)
    }

    private var widestSidebar: Double {
        let range = WorkspaceLayout.sidebarWidthRange
        guard windowWidth > 0 else { return range.upperBound }
        return min(max(windowWidth - WorkspaceLayout.editorMinWidth, range.lowerBound), range.upperBound)
    }

    private var shownSidebarWidth: Double {
        min(max(sidebarWidth, WorkspaceLayout.sidebarWidthRange.lowerBound), widestSidebar)
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(.rect)
            .offset(x: 4)
            .pointerStyle(.frameResize(position: .trailing))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? shownSidebarWidth
                        dragStartWidth = start
                        let proposed = start + value.translation.width
                        if proposed < WorkspaceLayout.sidebarWidthRange.lowerBound - 40 {
                            controller.toggleSidebar()
                            dragStartWidth = nil
                            sidebarWidth = max(start, WorkspaceLayout.sidebarWidthRange.lowerBound)
                            return
                        }
                        sidebarWidth = min(max(proposed, WorkspaceLayout.sidebarWidthRange.lowerBound), widestSidebar)
                    }
                    .onEnded { value in
                        if let start = dragStartWidth {
                            let proposed = start + value.translation.width
                            if proposed < WorkspaceLayout.sidebarWidthRange.lowerBound - 40 {
                                controller.toggleSidebar()
                                sidebarWidth = max(start, WorkspaceLayout.sidebarWidthRange.lowerBound)
                            }
                        }
                        dragStartWidth = nil
                    }
            )
    }
}

/// Prevents tab merging in fullscreen mode and seamlessly promotes new windows to fullscreen when needed.
struct WorkspaceWindowConfigurator: NSViewRepresentable {
    let target: WorkspaceTarget?
    static var pendingFullScreenTargets: Set<WorkspaceTarget> = []

    func makeNSView(context: Context) -> ConfiguratorView {
        ConfiguratorView(target: target)
    }

    func updateNSView(_ nsView: ConfiguratorView, context: Context) {
        nsView.target = target
        nsView.applyConfigurationIfNeeded()
    }

    final class ConfiguratorView: NSView {
        var target: WorkspaceTarget?
        private var didConfigureFullscreen = false

        init(target: WorkspaceTarget?) {
            self.target = target
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfigurationIfNeeded()
        }

        func applyConfigurationIfNeeded() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.tabbingMode = .disallowed
                window.collectionBehavior.insert(.fullScreenPrimary)
                if !self.didConfigureFullscreen,
                   let target = self.target,
                   WorkspaceWindowConfigurator.pendingFullScreenTargets.remove(target) != nil {
                    self.didConfigureFullscreen = true
                    if !window.styleMask.contains(.fullScreen) {
                        window.toggleFullScreen(nil)
                    }
                }
            }
        }
    }
}
