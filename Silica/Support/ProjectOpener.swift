import AppKit
import SwiftUI

enum WorkspaceTarget: Codable, Hashable, Sendable {
    case project(RecentProject.ID)
    case empty(UUID)
}

/// Shared "open a project" flow used by the welcome window, empty windows, and the menu bar.
struct ProjectOpener {
    let openWindow: OpenWindowAction

    private var store: RecentProjectsStore { .shared }

    /// The Open panel: a folder opens as a project; files open in the project they
    /// belong to (see `ExternalOpener`).
    func chooseAndOpen() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.prompt = "Open"
        panel.message = "Choose a project folder or files to open in Silica"
        guard panel.runModal() == .OK else { return }
        ExternalOpener.shared.openWindow = openWindow
        ExternalOpener.shared.open(panel.urls)
    }

    private var activeHostWindow: NSWindow? {
        let key = NSApp.keyWindow
        return key?.sheetParent ?? key ?? NSApp.mainWindow
    }

    func open(url: URL, toast: WorkspaceModel.Toast? = nil) {
        do {
            let project = try store.register(url)
            if let toast {
                ExternalOpener.shared.queueToast(toast, for: project.id)
            }
            if let emptyWindow = KeyEmptyWindow.shared.current,
               emptyWindow.window === activeHostWindow {
                emptyWindow.openProjectInPlace(projectID: project.id, url: url)
                return
            }
            if activeHostWindow?.styleMask.contains(.fullScreen) == true {
                WorkspaceWindowConfigurator.pendingFullScreenTargets.insert(.project(project.id))
            }
            openWindow(id: WindowID.workspace, value: WorkspaceTarget.project(project.id))
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func open(_ project: RecentProject) {
        do {
            let url = try store.resolveURL(for: project.id)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw CocoaError(.fileNoSuchFile)
            }
            store.markOpened(project.id)
            if let emptyWindow = KeyEmptyWindow.shared.current,
               emptyWindow.window === activeHostWindow {
                emptyWindow.openProjectInPlace(projectID: project.id, url: url)
                return
            }
            if activeHostWindow?.styleMask.contains(.fullScreen) == true {
                WorkspaceWindowConfigurator.pendingFullScreenTargets.insert(.project(project.id))
            }
            openWindow(id: WindowID.workspace, value: WorkspaceTarget.project(project.id))
        } catch {
            let alert = NSAlert()
            alert.messageText = "“\(project.name)” couldn’t be opened."
            alert.informativeText = "It may have been moved, renamed or deleted."
            alert.addButton(withTitle: "Remove from Recents")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                store.remove(project.id)
            }
        }
    }

    func openNewEmptyWindow() {
        let target = WorkspaceTarget.empty(UUID())
        if activeHostWindow?.styleMask.contains(.fullScreen) == true {
            WorkspaceWindowConfigurator.pendingFullScreenTargets.insert(target)
        }
        openWindow(id: WindowID.workspace, value: target)
    }
}

enum Finder {
    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func copyPath(_ url: URL) {
        copyPath(url.path(percentEncoded: false))
    }

    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}
