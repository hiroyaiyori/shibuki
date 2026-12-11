
@MainActor
protocol HostedVimDocument: VimFileDocument, Panel {
    var workspaceId: UUID { get }
}

extension FilePreviewPanel: HostedVimDocument {}
extension MarkdownPanel: HostedVimDocument {}

extension HostedVimDocument {
    func closeVimTab() -> Bool {
        let workspace = (self as? FilePreviewPanel)?.tabMetadataHost as? Workspace
            ?? AppDelegate.shared?.tabManagerFor(tabId: workspaceId)?.workspacesById[workspaceId]
        if let workspace, workspace.panels[id] === self,
           let tab = workspace.surfaceIdFromPanelId(id) {
            return workspace.requestCloseTabRecordingHistory(tab, force: true)
        }
        guard let dock = DockSplitStore.liveStore(containingPanel: id), dock.panels[id] === self,
              let tab = dock.surfaceId(forPanelId: id),
              let pane = dock.bonsplitController.paneId(containing: tab) else { return false }
        dock.markDockCloseHistoryEligible(panelId: id)
        dock.stageDockClosedPanelHistory(tabIds: [tab], inPane: pane)
        return dock.closePanel(id, force: true)
    }
}
