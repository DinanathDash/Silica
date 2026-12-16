import AppKit
import Combine
import SwiftUI

/// The workspace whose window is key, for menu commands and shortcuts to act on.
final class KeyWorkspace: ObservableObject {
    static let shared = KeyWorkspace()
    weak var current: WorkspaceModel? {
        didSet {
            objectWillChange.send()
        }
    }
    private init() {}

    private var keyMonitor: Any?
    private var pendingChord: String?
    private var chordTimestamp: TimeInterval = 0
    private static let nextTab = Keybind(key: "]", modifiers: [.shift, .command])!
    private static let previousTab = Keybind(key: "[", modifiers: [.shift, .command])!

    /// Shortcuts for the key workspace, handled here as well as in the menus because
    /// menu items bound to ⇧⌘ + a letter didn't reliably win over the plain ⌘ + letter
    /// items (⇧⌘V lost to Paste, ⇧⌘F to Find). Each one follows its command's keybind,
    /// so a keybind changed in Settings moves it here too.
    func installKeyboardShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keybinds = KeybindSettings.shared
            guard !keybinds.isRecorderWindow(event.window) else { return event }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])

            // Chord handling: ⌘K then W (or ⌘W) closes all saved tabs
            if let pending = self?.pendingChord, pending == "cmd+k" {
                self?.pendingChord = nil
                let elapsed = ProcessInfo.processInfo.systemUptime - (self?.chordTimestamp ?? 0)
                if elapsed < 2.0, event.charactersIgnoringModifiers?.lowercased() == "w" {
                    if let workspace = self?.current {
                        DispatchQueue.main.async {
                            workspace.closeAllSavedTabs()
                        }
                    }
                    return nil
                }
            }

            if flags == .command, (event.keyCode == 40 || event.charactersIgnoringModifiers?.lowercased() == "k") {
                if let workspace = self?.current {
                    let firstResponder = event.window?.firstResponder
                    let terminalView = workspace.terminal?.view
                    let isTerminalActive = workspace.terminal?.isFocused == true &&
                        ((firstResponder is TerminalView) ||
                        (terminalView != nil && (firstResponder as? NSView)?.isDescendant(of: terminalView!) == true))

                    if isTerminalActive, let terminal = workspace.terminal {
                        DispatchQueue.main.async {
                            terminal.clear()
                        }
                        return nil
                    }
                }
                self?.pendingChord = "cmd+k"
                self?.chordTimestamp = ProcessInfo.processInfo.systemUptime
                return nil
            }
            // Quick Open's field takes focus a moment after the panel appears; keys typed
            // in between (⌘L then a quick "100") belong in the query, not the editor.
            if let workspace = self?.current, workspace.isQuickOpenVisible,
               !flags.contains(.command), !flags.contains(.control),
               !((event.window?.firstResponder as? NSTextView)?.isFieldEditor ?? false),
               let characters = event.characters, !characters.isEmpty,
               characters.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && $0.value < 0xF700 }) {
                workspace.quickOpen.query += characters
                return nil
            }
            // Escape to close Settings panel when open
            if event.keyCode == 53,
               flags.isEmpty, !((event.window?.firstResponder as? NSTextView)?.isFieldEditor ?? false) {
                if let workspace = self?.current, workspace.isSettingsVisible {
                    workspace.hideSettings()
                    return nil
                }
                if let empty = KeyEmptyWindow.shared.current, empty.isSettingsVisible {
                    empty.hideSettings()
                    return nil
                }
            }
            // ⌘⌫ (Move to Trash) and ⌘⌥⌫ (Delete Immediately) for selected item(s) in file tree
            if (event.keyCode == 51 || event.keyCode == 117),
               let workspace = self?.current,
               (!workspace.selections.isEmpty || workspace.selection != nil),
               workspace.treeEdit == nil,
               workspace.sidebarMode == .explorer {
                let firstResponder = event.window?.firstResponder
                let isEditingField = (firstResponder as? NSTextView)?.isFieldEditor ?? false
                let isEditorTextView = (firstResponder as? NSTextView) != nil &&
                    (firstResponder === workspace.activeBuffer?.textController?.textView)
                let isTerminalFocused = workspace.terminal?.isFocused == true

                if !isEditingField && !isEditorTextView && !isTerminalFocused {
                    let targets = !workspace.selections.isEmpty ? Array(workspace.selections) : (workspace.selection.map { [$0] } ?? [])
                    if flags == [.command, .option] {
                        DispatchQueue.main.async {
                            workspace.deleteImmediately(targets)
                        }
                        return nil
                    } else if flags == .command {
                        DispatchQueue.main.async {
                            workspace.moveToTrash(targets)
                        }
                        return nil
                    }
                }
            }
            // ⌘C (Copy) and ⌘V (Paste) for file tree when explorer is active
            if flags == .command, (event.charactersIgnoringModifiers?.lowercased() == "c" || event.charactersIgnoringModifiers?.lowercased() == "v"),
               let workspace = self?.current,
               workspace.treeEdit == nil,
               workspace.sidebarMode == .explorer {
                let firstResponder = event.window?.firstResponder
                let isEditingField = (firstResponder as? NSTextView)?.isFieldEditor ?? false
                let isEditorTextView = (firstResponder as? NSTextView) != nil &&
                    (firstResponder === workspace.activeBuffer?.textController?.textView)
                let isTerminalFocused = workspace.terminal?.isFocused == true

                if !isEditingField && !isEditorTextView && !isTerminalFocused {
                    if event.charactersIgnoringModifiers?.lowercased() == "c" {
                        if !workspace.selections.isEmpty || workspace.selection != nil {
                            DispatchQueue.main.async {
                                workspace.copySelectionToClipboard()
                            }
                            return nil
                        }
                    } else if event.charactersIgnoringModifiers?.lowercased() == "v" {
                        if workspace.canPasteFromClipboard {
                            let folder = workspace.targetFolderForPaste()
                            DispatchQueue.main.async {
                                workspace.pasteClipboard(into: folder)
                            }
                            return nil
                        }
                    }
                }
            }

            // Not while a sheet or alert is up.
            guard event.window?.attachedSheet == nil, NSApp.modalWindow == nil,
                  let pressed = Keybind(event: event) else { return event }

            // Settings (⌘,) toggles integrated Settings in active workspace or empty window.
            if keybinds.isKeybind(pressed, of: FixedKeyCommand.settings) {
                if let workspace = self?.current {
                    workspace.toggleSettings()
                    return nil
                }
                if let empty = KeyEmptyWindow.shared.current {
                    empty.toggleSettings()
                    return nil
                }
            }

            // ⇧⌘N opens a new empty workspace window regardless of which window or view is focused.
            if keybinds.isKeybind(pressed, of: FixedKeyCommand.newWindow),
               let openWindow = ExternalOpener.shared.openWindow {
                DispatchQueue.main.async {
                    ProjectOpener(openWindow: openWindow).openNewEmptyWindow()
                }
                return nil
            }

            // Toggle blank sidebar in active empty window.
            if self?.current == nil, let empty = KeyEmptyWindow.shared.current,
               keybinds.isKeybind(pressed, of: ConfigKeyCommand.toggleSidebar) {
                DispatchQueue.main.async {
                    empty.toggleSidebar()
                }
                return nil
            }

            guard let workspace = self?.current else { return event }
            // In the terminal, a keybind without ⌘ goes to the shell; see ConfigKeyCommand.
            let terminalHasFocus = workspace.terminal?.isFocused == true
            func runs(_ command: ConfigKeyCommand) -> Bool {
                keybinds.isKeybind(pressed, of: command)
                    && !(terminalHasFocus && command.leavesToShell(pressed))
            }
            switch pressed {
            case _ where runs(.togglePreview):
                guard workspace.activeBuffer?.previewFormat != nil else { return event }
                workspace.togglePreview()
            case _ where runs(.findInProject):
                workspace.showSearch()
            case _ where runs(.sourceControl):
                workspace.toggleSourceControl()
            case _ where keybinds.isKeybind(pressed, of: FixedKeyCommand.explorer):
                workspace.showExplorer()
            case _ where keybinds.isKeybind(pressed, of: FixedKeyCommand.saveAs):
                guard workspace.activeBuffer?.textController != nil else { return event }
                workspace.saveActiveAs()
            case _ where keybinds.isKeybind(pressed, of: FixedKeyCommand.closeWindow):
                event.window?.performClose(nil)
            // Here as well as in the menu, for keybinds such as ⇧⌘]: the menu item could
            // lose ⇧⌘] to Indent's ⌘].
            case _ where runs(.selectNextTab):
                guard workspace.canSelectOtherTab else { return event }
                workspace.selectTab(offsetBy: 1)
            case _ where runs(.selectPreviousTab):
                guard workspace.canSelectOtherTab else { return event }
                workspace.selectTab(offsetBy: -1)
            // The panes' commands, for keybinds such as ⇧⌘D: the menu item could lose
            // it to Split Right's ⌘D.
            case _ where runs(.splitRight):
                workspace.splitPane(.horizontal)
            case _ where runs(.splitDown):
                workspace.splitPane(.vertical)
            case _ where runs(.focusNextPane):
                guard workspace.layout.isSplit else { return event }
                workspace.focusPane(offsetBy: 1)
            case _ where runs(.focusPreviousPane):
                guard workspace.layout.isSplit else { return event }
                workspace.focusPane(offsetBy: -1)
            case _ where runs(.closePane):
                guard workspace.layout.isSplit else { return event }
                workspace.closePane()
            // The other usual pair for stepping through tabs, next to the menu's keybind,
            // unless a command uses it.
            case _ where keybinds.isSameKeystroke(pressed, Self.nextTab) && !keybinds.isBound(pressed):
                workspace.selectTab(offsetBy: 1)
            case _ where keybinds.isSameKeystroke(pressed, Self.previousTab) && !keybinds.isBound(pressed):
                workspace.selectTab(offsetBy: -1)
            default:
                return event
            }
            return nil
        }
    }
}

/// Invisible view that reports when its window becomes or stops being key.
struct KeyWindowTracker: NSViewRepresentable {
    let workspace: WorkspaceModel

    func makeNSView(context: Context) -> TrackerView {
        TrackerView(workspace: workspace)
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {
        nsView.workspace = workspace
    }

    final class TrackerView: NSView {
        weak var workspace: WorkspaceModel?

        init(workspace: WorkspaceModel) {
            self.workspace = workspace
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            workspace?.window = window
            workspace?.isFullScreen = window.styleMask.contains(.fullScreen)
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyStateDidChange),
                name: NSWindow.didBecomeKeyNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyStateDidChange),
                name: NSWindow.didResignKeyNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.didEnterFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.didExitFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.willEnterFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.willExitFullScreenNotification, object: window
            )
            if window.isKeyWindow { keyStateDidChange() }
        }

        @objc private func fullScreenStateDidChange(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let workspace = self.workspace, let window = self.window else { return }
                let isEntering = notification.name == NSWindow.willEnterFullScreenNotification || notification.name == NSWindow.didEnterFullScreenNotification
                let isExiting = notification.name == NSWindow.willExitFullScreenNotification || notification.name == NSWindow.didExitFullScreenNotification
                let isFS: Bool
                if isEntering {
                    isFS = true
                } else if isExiting {
                    isFS = false
                } else {
                    isFS = window.styleMask.contains(.fullScreen)
                }
                if workspace.isFullScreen != isFS {
                    withAnimation(.smooth(duration: 0.25)) {
                        workspace.isFullScreen = isFS
                    }
                }
            }
        }

        /// Published a turn later: this is reached in the middle of a SwiftUI view update
        /// (the view joining a window that is already key, or SwiftUI making the window
        /// key), where changing what `AppCommands` observes isn't allowed.
        @objc private func keyStateDidChange() {
            DispatchQueue.main.async { [weak self] in self?.publishKeyState() }
        }

        /// Reads the window's state now rather than trusting the notification, so a
        /// window that became key and resigned again before this ran isn't published.
        private func publishKeyState() {
            guard let workspace else { return }
            let key = KeyWorkspace.shared
            if window?.isKeyWindow == true {
                if key.current !== workspace { key.current = workspace }
            } else if key.current === workspace {
                key.current = nil
            }
        }
    }
}

/// Controller for an open empty workspace window (⇧⌘N) before a folder is opened.
@Observable
final class EmptyWindowController {
    var isSidebarVisible = false
    var isFullScreen = false
    var isSettingsVisible = false
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var onOpenProject: ((RecentProject.ID, URL) -> Void)?

    func toggleSidebar() {
        withAnimation(.snappy) { isSidebarVisible.toggle() }
    }

    func toggleSettings() {
        withAnimation(Chrome.panelSlide) { isSettingsVisible.toggle() }
    }

    func hideSettings() {
        guard isSettingsVisible else { return }
        withAnimation(Chrome.panelSlide) { isSettingsVisible = false }
    }

    func openProjectInPlace(projectID: RecentProject.ID, url: URL) {
        onOpenProject?(projectID, url)
    }
}

/// Tracks the empty workspace window whose window is currently key.
final class KeyEmptyWindow: ObservableObject {
    static let shared = KeyEmptyWindow()
    weak var current: EmptyWindowController? {
        didSet {
            objectWillChange.send()
        }
    }
    private init() {}
}

struct EmptyWindowTracker: NSViewRepresentable {
    let controller: EmptyWindowController

    func makeNSView(context: Context) -> TrackerView {
        TrackerView(controller: controller)
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {
        nsView.controller = controller
    }

    final class TrackerView: NSView {
        weak var controller: EmptyWindowController?

        init(controller: EmptyWindowController) {
            self.controller = controller
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            controller?.window = window
            controller?.isFullScreen = window.styleMask.contains(.fullScreen)
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyStateDidChange),
                name: NSWindow.didBecomeKeyNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyStateDidChange),
                name: NSWindow.didResignKeyNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.didEnterFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.didExitFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.willEnterFullScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenStateDidChange),
                name: NSWindow.willExitFullScreenNotification, object: window
            )
            if window.isKeyWindow { keyStateDidChange() }
        }

        @objc private func fullScreenStateDidChange(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let controller = self.controller, let window = self.window else { return }
                let isEntering = notification.name == NSWindow.willEnterFullScreenNotification || notification.name == NSWindow.didEnterFullScreenNotification
                let isExiting = notification.name == NSWindow.willExitFullScreenNotification || notification.name == NSWindow.didExitFullScreenNotification
                let isFS: Bool
                if isEntering {
                    isFS = true
                } else if isExiting {
                    isFS = false
                } else {
                    isFS = window.styleMask.contains(.fullScreen)
                }
                if controller.isFullScreen != isFS {
                    withAnimation(.smooth(duration: 0.25)) {
                        controller.isFullScreen = isFS
                    }
                }
            }
        }

        @objc private func keyStateDidChange() {
            DispatchQueue.main.async { [weak self] in self?.publishKeyState() }
        }

        private func publishKeyState() {
            guard let controller else { return }
            let key = KeyEmptyWindow.shared
            if window?.isKeyWindow == true {
                if key.current !== controller { key.current = controller }
            } else if key.current === controller {
                key.current = nil
            }
        }
    }
}

