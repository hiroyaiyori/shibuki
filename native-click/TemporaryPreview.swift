import Bonsplit
import SwiftUI

/// Interactive files and graphs follow the terminal link's right-hand destination.
/// A request from the preview itself stays in that pane.
@MainActor
struct DevKitPreviewPlacement {
    let workspace: Workspace
    let source: PaneID
    let destination: PaneID?
    let context: PaneID
    private static let origins = NSMapTable<AnyObject, NSUUID>.weakToStrongObjects()

    static func origin(of panel: (any Panel)?, in workspace: Workspace) -> PaneID? {
        guard let panel, let uuid = origins.object(forKey: panel) else { return nil }
        let pane = PaneID(id: uuid as UUID)
        return workspace.bonsplitController.allPaneIds.contains(pane) ? pane : nil
    }

    init(_ workspace: Workspace, from pane: PaneID) {
        self.workspace = workspace
        source = pane
        let id = workspace.effectiveSelectedPanelId(inPane: pane)
        let panel = id.flatMap { workspace.panels[$0] }
        let origin = Self.origin(of: panel, in: workspace)
        context = origin ?? pane
        if workspace.layoutMode == .canvas || workspace.isRemoteTmuxMirror || (origin != nil && origin != pane) {
            destination = pane
        } else if let id, let right = workspace.preferredRightSideTargetPane(fromPanelId: id) {
            destination = right
        } else if workspace.bonsplitController.allPaneIds.count > 1,
                  panel is FilePreviewPanel || panel is MarkdownPanel || panel is BrowserPanel {
            destination = pane
        } else {
            destination = nil
        }
    }

    /// Use the normal tab constructors (including their SSH browser configuration).
    /// Split with the new tab already present; in a narrow window leave it as a tab.
    func open(_ make: (PaneID, Bool) -> (any Panel)?) -> (any Panel)? {
        guard workspace.bonsplitController.allPaneIds.contains(source),
              let panel = make(destination ?? source, destination != nil) else { return nil }
        reveal(panel)
        return panel
    }

    func reveal(_ panel: any Panel) {
        if let current = workspace.paneId(forPanelId: panel.id),
           let tab = workspace.surfaceIdFromPanelId(panel.id) {
            if let destination, destination != current {
                _ = workspace.bonsplitController.moveTab(tab, toPane: destination)
            } else if destination == nil, current == source, workspace.bonsplitController.tabIds(inPane: source).count > 1 {
                _ = workspace.splitPaneMovingTab(source, orientation: .horizontal, movingTab: tab,
                                                 insertFirst: false, focusIntent: .activateMovedTab)
            }
        }
        Self.origins.setObject(context.id as NSUUID, forKey: panel)
        workspace.focusPanel(panel.id)
    }

    func file(_ path: String) -> FilePreviewPanel? {
        open { pane, focus in workspace.newFilePreviewSurface(inPane: pane, filePath: path, focus: focus) } as? FilePreviewPanel
    }

    func document(_ path: String) -> (any Panel)? {
        open { pane, focus in workspace.openFileSurfaces(inPane: pane, filePaths: [path], focus: focus).first }
    }

    func browser(_ url: URL) -> BrowserPanel? {
        open { pane, focus in
            workspace.newBrowserSurface(inPane: pane, url: url, focus: focus,
                                        bypassInsecureHTTPHostOnce: "localhost", allowsExternalBrowserFallback: false)
        } as? BrowserPanel
    }
}

/// A temporary preview stays open while its tab is selected in its pane
/// and its workspace is active.
@MainActor
final class DevKitPreviews: ObservableObject {
    static let shared = DevKitPreviews()
    @Published private(set) var temporary: Set<UUID> = []
    private struct FileKey: Equatable {
        let origin: String
        let path: String
    }
    private var files: [UUID: FileKey] = [:]
    private var owners: [UUID: UUID] = [:]

    func directory(for panel: UUID, in workspace: Workspace) -> String? {
        if let directory = (workspace.panels[panel] as? RightSidebarToolPanel)?.directory,
           directory.matches(workspace, panel: panel) { return directory.path }
        guard owners[panel] == workspace.id, let path = files[panel]?.path, path.hasPrefix("/") else { return nil }
        return (path as NSString).deletingLastPathComponent
    }

    func focusExisting(_ workspace: Workspace, pane: PaneID, origin: String, path: String) -> Bool {
        let key = FileKey(origin: origin, path: path)
        let placement = DevKitPreviewPlacement(workspace, from: pane)
        guard let id = workspace.panels.keys.first(where: {
            files[$0] == key && workspace.paneId(forPanelId: $0) == (placement.destination ?? pane)
        }), let panel = workspace.panels[id] else { return false }
        placement.reveal(panel)
        return true
    }

    func opened(_ id: UUID, in workspace: Workspace, origin: String, path: String) {
        // Pinned file identities also support returning to the same file.
        for old in owners.filter({ $0.value == workspace.id && workspace.panels[$0.key] == nil }).keys {
            owners.removeValue(forKey: old)
            files.removeValue(forKey: old)
            temporary.remove(old)
        }
        files[id] = FileKey(origin: origin, path: path)
        owners[id] = workspace.id
        temporary.insert(id)
        observe(id, workspace)
    }

    func pin(_ id: UUID, in workspace: Workspace) {
        temporary.remove(id)
        workspace.setPanelPinned(panelId: id, pinned: true)
    }

    func togglePin(_ id: UUID, in workspace: Workspace) {
        if workspace.isPanelPinned(id) {
            workspace.setPanelPinned(panelId: id, pinned: false)
            if files[id] != nil {
                temporary.insert(id)
                observe(id, workspace)
            }
        } else {
            pin(id, in: workspace)
        }
    }

    private(set) var fileBeingClosedByUser: UUID?

    /// Bonsplit checks pin protection synchronously, before the normal dirty-file confirmation.
    func closeFromTabCommand(_ id: UUID, in workspace: Workspace) -> Bool {
        guard workspace.isPanelPinned(id), let panel = workspace.panels[id],
              panel.panelType == .filePreview || panel.panelType == .markdown || files[id] != nil else {
            return workspace.closePanel(id)
        }
        let previous = fileBeingClosedByUser
        fileBeingClosedByUser = id
        defer { fileBeingClosedByUser = previous }
        return workspace.closePanel(id)
    }

    func isDisposable(_ id: UUID, in workspace: Workspace) -> Bool {
        temporary.contains(id) && !workspace.isPanelPinned(id) && workspace.panels[id]?.isDirty == false
    }

    private func observe(_ id: UUID, _ workspace: Workspace) {
        guard temporary.contains(id) else { return }
        let selectedInPane = withObservationTracking {
            let controller = workspace.bonsplitController
            guard workspace.owningTabManager?.selectedTabId == workspace.id,
                  let tab = workspace.surfaceIdFromPanelId(id),
                  let pane = controller.paneId(containing: tab) else { return false }
            return controller.selectedTabId(inPane: pane) == tab
        } onChange: { [weak self, weak workspace] in
            // Read the settled selection after bonsplit finishes the mutation.
            DispatchQueue.main.async {
                guard let self, let workspace else { return }
                self.observe(id, workspace)
            }
        }
        guard !selectedInPane else { return }
        let close = isDisposable(id, in: workspace)
        temporary.remove(id)
        if close, workspace.surfaceIdFromPanelId(id) != nil { _ = workspace.closePanel(id) }
    }
}
