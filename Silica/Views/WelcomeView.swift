import SwiftUI
import UniformTypeIdentifiers

struct WelcomeView: View {
    @Environment(\.openWindow) private var openWindow
    private var opener: ProjectOpener { ProjectOpener(openWindow: openWindow) }

    var body: some View {
        WelcomeContentView(
            onChooseProject: { opener.chooseAndOpen() },
            onOpenRecent: { opener.open($0) },
            onOpenClonedURL: { opener.open(url: $0) },
            onDropURL: { url in
                ExternalOpener.shared.openWindow = openWindow
                ExternalOpener.shared.open([url])
            }
        )
        // Up into the hidden title bar, so the recents list runs the window's full
        // height and the hero centers on the whole window.
        .ignoresSafeArea(.container, edges: .top)
        // Behind-window blur for the whole welcome window, unless Settings makes it opaque.
        .containerBackground(for: .window) {
            WindowBackgroundView()
        }
        .onAppear { ExternalOpener.shared.openWindow = openWindow }
    }
}

/// Shared Welcome screen content used by both the Welcome window and empty workspace windows (⇧⌘N).
struct WelcomeContentView: View {
    let onChooseProject: () -> Void
    let onOpenRecent: (RecentProject) -> Void
    let onOpenClonedURL: (URL) -> Void
    let onDropURL: (URL) -> Void
    var dropCornerRadius: CGFloat = 26
    var centeredInContainer: Bool = false

    @State private var isDropTargeted = false
    @State private var isShowingClone = false

    private var store: RecentProjectsStore { .shared }

    var body: some View {
        Group {
            if centeredInContainer {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        hero
                            .frame(width: geo.size.width < 660 ? 250 : 330)
                        rightColumn
                            .padding(.vertical, 18)
                            .padding(.trailing, 18)
                    }
                    .frame(maxWidth: 780, maxHeight: 480)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack(spacing: 0) {
                    hero
                        .frame(width: 330)
                    rightColumn
                        .padding(.vertical, 18)
                        .padding(.trailing, 18)
                }
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: dropCornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            // The app icon, which carries its own margin and shadow.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 112, height: 112)

            Text("Silica")
                .font(.system(size: 30, weight: .bold))
                .padding(.top, 8)

            Text("Version \(Bundle.main.shortVersion)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 4)

            Spacer(minLength: 18)

            VStack(spacing: 10) {
                Button(action: onChooseProject) {
                    Label("Open Project…", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .glassButtonStyle(prominent: true)
                .keyboardShortcut("o")

                Button {
                    withAnimation(Chrome.cloneMorph) {
                        isShowingClone.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        SourceControlIcon(type: .github, size: 14)
                        Text("Clone from GitHub…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .glassButtonStyle()

                if let last = store.projects.first {
                    Button {
                        onOpenRecent(last)
                    } label: {
                        Label("Reopen “\(last.name)”", systemImage: "arrow.uturn.backward")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .glassButtonStyle()
                }
            }
            .controlSize(.extraLarge)
            .glassContainer(spacing: 12)
            .frame(width: 230)

            Text("or drop a project folder anywhere in this window")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 12)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 32)
    }

    // MARK: Right Column (Recents / Clone)

    private var rightColumn: some View {
        ZStack {
            recents
                .opacity(isShowingClone ? 0 : 1)
                .offset(x: isShowingClone ? -18 : 0)
                .allowsHitTesting(!isShowingClone)
                .accessibilityHidden(isShowingClone)

            if isShowingClone {
                GitHubCloneView(
                    style: .rightPane,
                    onDismiss: {
                        withAnimation(Chrome.cloneMorph) {
                            isShowingClone = false
                        }
                    },
                    onCloned: { _, clonedURL in
                        withAnimation(Chrome.cloneMorph) {
                            isShowingClone = false
                        }
                        onOpenClonedURL(clonedURL)
                    }
                )
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(Chrome.cloneMorph, value: isShowingClone)
    }

    // MARK: Recents

    private var recents: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent Projects")
                    .font(.headline)
                Spacer()
                if !store.projects.isEmpty {
                    Button("Clear") { store.clear() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            if store.projects.isEmpty {
                ContentUnavailableView(
                    "No Recent Projects",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Projects you open will show up here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(store.projects) { project in
                            RecentProjectRow(project: project) {
                                onOpenRecent(project)
                            } remove: {
                                withAnimation { store.remove(project.id) }
                            }
                        }
                    }
                }
                .softVerticalScrollEdges()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Drop

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in
                onDropURL(url)
            }
        }
        return true
    }
}

private struct RecentProjectRow: View {
    let project: RecentProject
    let open: () -> Void
    let remove: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                ProjectIconMark(icon: project.effectiveIcon, fallbackURL: URL(filePath: project.path), size: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Text(project.displayPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if isHovering {
                    Button(action: remove) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassTooltip("Remove from Recents")
                } else {
                    Text(project.lastOpened.formatted(.relative(presentation: .named)))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isHovering ? Color.primary.opacity(0.07) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Open", action: open)
            Button("Show in Finder") { Finder.reveal(URL(filePath: project.path)) }
            Button("Copy Path") { Finder.copyPath(URL(filePath: project.path)) }
            Divider()
            Button("Remove from Recents", role: .destructive, action: remove)
        }
    }
}

extension Bundle {
    var shortVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
}
