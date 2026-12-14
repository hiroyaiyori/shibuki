import Bonsplit
import SwiftUI

/// A folder belongs to the terminal's filesystem, even after focus moves to another tab.
struct DevKitDirectory: Equatable {
    var path: String
    let remote: WorkspaceRemoteConfiguration?
    let guest: DevKitContainerTarget?

    @MainActor
    func matches(_ workspace: Workspace, panel: UUID) -> Bool {
        workspace.remoteConfiguration == remote && DevKitContainerGroups.shared.target(workspace, panel) == guest
    }

    @MainActor
    @discardableResult
    static func open(_ path: String, in workspace: Workspace, from pane: PaneID,
                     remote: WorkspaceRemoteConfiguration?, guest: DevKitContainerTarget?) -> Bool {
        guard path.hasPrefix("/"), workspace.remoteConfiguration == remote,
              !workspace.isRetiredFromOwningTabManager else { return false }
        let location = Self(path: path, remote: remote, guest: guest)
        let placement = DevKitPreviewPlacement(workspace, from: pane)
        let existing = workspace.panels.values.compactMap { $0 as? RightSidebarToolPanel }.first {
            $0.directory == location && workspace.paneId(forPanelId: $0.id) == (placement.destination ?? pane)
        }
        if let existing {
            placement.reveal(existing)
        } else {
            // Keep this tab when a child file replaces the temporary preview in its pane.
            guard placement.open({ target, focus in
                guard let tab = workspace.newRightSidebarToolSurface(inPane: target, mode: .files, focus: focus)
                    else { return nil }
                if let guest { DevKitContainerGroups.shared.assign(guest, workspace: workspace, panel: tab.id) }
                tab.showDirectory(location)
                return tab
            }) != nil else { return false }
        }
        if let manager = workspace.owningTabManager, manager.selectedWorkspace === workspace,
           let state = AppDelegate.shared?.mainWindowContext(for: manager)?.fileExplorerState {
            state.mode = .files
            state.setVisible(true)
        }
        return true
    }
}

struct DevKitDirectoryTab: View {
    @ObservedObject var workspace: Workspace
    let panel: RightSidebarToolPanel
    let directory: DevKitDirectory
    @State private var query = ""

    var body: some View {
        if directory.matches(workspace, panel: panel.id) {
            DevKitRemoteFiles(workspace: workspace, remote: directory.remote, guest: directory.guest,
                root: Binding(get: { directory.path }, set: { path in
                    guard let path else { return }
                    var next = directory
                    next.path = path
                    panel.showDirectory(next)
                }), query: $query, showsGit: false, directoryPanelID: panel.id)
        } else {
            Text("接続先が変わりました。元のターミナルからフォルダを開き直してください。")
                .foregroundStyle(.secondary).padding()
        }
    }
}
