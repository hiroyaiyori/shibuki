import WebKit
import CmuxSurfaceCatalogModel

/// The immutable Docker ID determines the filesystem. Session identifies a guest
/// shell independently of display titles, which users and agents can change.
struct DevKitContainerTarget: Codable, Equatable {
    let host: String
    let container: String
    let name: String
    let root: String
    let home: String
    let program: String
    let port: Int
    let key: String
    var session: String?

    var preview: WorkspacePathPreview {
        WorkspacePathPreview(host: host, root: root, port: port, key: key)
    }
}

struct DevKitTabGroup: Identifiable {
    enum ID: Hashable {
        case host
        case container(String)
    }

    let id: ID
    let title: String
    var panels: [UUID]
}

@MainActor
final class DevKitContainerGroups: ObservableObject {
    static let shared = DevKitContainerGroups()
    private let defaults = UserDefaults.standard
    private var members: [UUID: [String: DevKitContainerTarget]] = [:]
    @Published private(set) var busy = Set<UUID>()

    private func key(_ workspace: UUID) -> String { "nmux.containerTabs." + workspace.uuidString }
    private func records(_ workspace: UUID) -> [String: DevKitContainerTarget] {
        if let cached = members[workspace] { return cached }
        let stored = defaults.data(forKey: key(workspace)).flatMap {
            try? JSONDecoder().decode([String: DevKitContainerTarget].self, from: $0)
        } ?? [:]
        members[workspace] = stored
        return stored
    }

    func grouped(_ workspace: Workspace) -> Bool { !records(workspace.id).isEmpty }

    func target(_ workspace: Workspace, _ panel: UUID?) -> DevKitContainerTarget? {
        guard let panel, let surface = workspace.panels[panel] else { return nil }
        let saved = records(workspace.id)
        guard let t = saved[surface.stableSurfaceId.uuidString] ?? saved[panel.uuidString],
              t.host == workspace.remoteConfiguration?.destination else { return nil }
        return t
    }

    func tabGroups(in workspace: Workspace) -> [DevKitTabGroup] {
        var groups: [DevKitTabGroup.ID: DevKitTabGroup] = [:]
        for panel in workspace.orderedPanelIds {
            let target = target(workspace, panel)
            let id = target.map { DevKitTabGroup.ID.container($0.container) } ?? .host
            let title = target?.name ?? workspace.remoteConfiguration.map { "ホスト · " + $0.destination } ?? "ローカル"
            groups[id, default: DevKitTabGroup(id: id, title: title, panels: [])].panels.append(panel)
        }
        return groups.values.sorted { lhs, rhs in
            switch (lhs.id, rhs.id) {
            case (.host, .container): return true
            case let (.container(a), .container(b)):
                let order = lhs.title.localizedStandardCompare(rhs.title)
                return order == .orderedSame ? a < b : order == .orderedAscending
            default: return false
            }
        }
    }

    func assign(_ target: DevKitContainerTarget?, workspace: Workspace, panel: UUID) {
        guard let surface = workspace.panels[panel] else { return }
        var items = records(workspace.id)
        let liveIDs = Set(workspace.panels.values.map { $0.stableSurfaceId.uuidString }).union(workspace.panels.keys.map(\.uuidString))
        items = items.filter { liveIDs.contains($0.key) }
        items.removeValue(forKey: panel.uuidString)
        items[surface.stableSurfaceId.uuidString] = target
        members[workspace.id] = items
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: key(workspace.id)) }
        objectWillChange.send()
    }

    private func error(_ text: String) {
        let box = NSAlert()
        box.messageText = "コンテナを開けませんでした"
        box.informativeText = text
        if let win = NSApp.keyWindow { box.beginSheetModal(for: win) } else { box.runModal() }
    }

    private func run(_ workspace: Workspace, _ args: [String], completion: @escaping @MainActor (Data) -> Void) {
        guard let remote = workspace.remoteConfiguration, remote.transport == .ssh,
              let script = Bundle.main.url(forResource: "container_groups", withExtension: "py", subdirectory: "devkit"),
              busy.insert(workspace.id).inserted else { return }
        dlog("nmux.container.\(args[0]).start")
        let ssh = remote.batchSSHCommandArguments(command: "", effectiveSSHOptions: remote.sshOptions)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script.path, args[0], remote.destination] + Array(args.dropFirst())
        var env = remote.sshProcessEnvironment(inheriting: ProcessInfo.processInfo.environment)
        env["NMUX_GRAPH_SSH"] = (try? JSONEncoder().encode(Array(ssh.dropLast()))).map { String(decoding: $0, as: UTF8.self) }
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        task.standardOutput = stdout
        task.standardError = stderr
        let output = ProcessOutputCollector(stdout: stdout, stderr: stderr)
        output.start()
        task.terminationHandler = { task in
            let message = output.finish()
            Task { @MainActor in
                self.busy.remove(workspace.id)
                dlog("nmux.container.\(args[0]).finish status=\(task.terminationStatus)")
                guard !workspace.isRetiredFromOwningTabManager, let current = workspace.remoteConfiguration,
                      current.transport == .ssh, current.destination == remote.destination,
                      current.batchSSHCommandArguments(command: "", effectiveSSHOptions: current.sshOptions) == ssh else { return }
                if task.terminationStatus == 0 { completion(Data(message.utf8)) }
                else { self.error(message) }
            }
        }
        do { try task.run() } catch {
            output.cancel()
            busy.remove(workspace.id)
            self.error(error.localizedDescription)
        }
    }

    private struct Choice: Decodable { let id: String; let name: String; let image: String }

    func choose(_ workspace: Workspace) {
        guard let window = workspace.owningTabManager?.window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        run(workspace, ["list"]) { [weak window] data in
            guard let window else { return }
            guard let choices = try? JSONDecoder().decode([Choice].self, from: data) else {
                self.error("Docker の一覧を読み取れません"); return
            }
            let box = NSAlert()
            box.messageText = "コンテナを開く"
            if choices.isEmpty {
                box.informativeText = "この SSH 接続先に実行中のコンテナはありません。"
                box.beginSheetModal(for: window)
                return
            }
            let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
            for choice in choices { menu.addItem(withTitle: choice.name + "  ·  " + choice.image) }
            box.accessoryView = menu
            box.addButton(withTitle: "開く")
            box.addButton(withTitle: "キャンセル")
            dlog("nmux.container.picker.present count=\(choices.count)")
            box.beginSheetModal(for: window) { response in
                dlog("nmux.container.picker.dismiss open=\(response == .alertFirstButtonReturn)")
                guard response == .alertFirstButtonReturn, !workspace.isRetiredFromOwningTabManager else { return }
                let choice = choices[menu.indexOfSelectedItem]
                guard let anchor = workspace.focusedPanelId else { return }
                if let tab = workspace.orderedPanelIds.first(where: {
                    self.target(workspace, $0)?.container == choice.id && workspace.terminalPanel(for: $0) != nil
                }), let existing = self.target(workspace, tab) {
                    self.openContainer(existing, in: workspace, from: anchor)
                    return
                }
                self.run(workspace, ["prepare", choice.id, workspace.id.uuidString]) { prepared in
                    guard let target = try? JSONDecoder().decode(DevKitContainerTarget.self, from: prepared),
                          target.host == workspace.remoteConfiguration?.destination, target.container == choice.id else {
                        self.error("コンテナの接続情報を確認できません"); return
                    }
                    self.openContainer(target, in: workspace, from: anchor)
                }
            }
        }
    }

    func hasGraphIcon(_ workspace: Workspace, panel id: UUID) -> Bool {
        guard let panel = workspace.panels[id] else { return false }
        let url = (panel as? BrowserPanel)?.currentURLForTabDuplication
            ?? (panel as? DeferredBrowserPanel)?.sessionPanelSnapshot.browser?.urlString.flatMap(URL.init(string:))
        guard let url, url.scheme == "http", ["localhost", "127.0.0.1"].contains(url.host ?? "") else { return false }
        let title = panel.displayTitle.lowercased()
        let recorded = defaults.dictionary(forKey: key(workspace.id) + ".graphRoots")?[panel.stableSurfaceId.uuidString] != nil
        if recorded, let browser = panel as? BrowserPanel {
            installGraphTagClick(in: browser)
        }
        return recorded || title == "git-graph" || title == "git graph"
    }

    /// Older gg servers treat a tag on a branch row as an expand/collapse button.
    /// Use gg's existing commit detail route in the same web view.
    private func installGraphTagClick(in browser: BrowserPanel) {
        let source = #"""
        (() => {
            if (location.protocol !== 'http:' || !['localhost','127.0.0.1'].includes(location.hostname)
                || location.pathname !== '/' || window.nmuxTagClick) return;
            window.nmuxTagClick = true;
            document.addEventListener('click', event => {
                if (!event.metaKey || event.button !== 0 || event.shiftKey || event.ctrlKey || event.altKey) return;
                const row = event.target.closest?.('button[data-row-kind="ref"]');
                if (!row?.querySelector('.ref-tag')) return;
                const match = /^ref:([0-9a-f]{7,64})$/.exec(row?.dataset.rowKey || '');
                if (!match || document.title.toLowerCase() !== 'git-graph') return;
                event.preventDefault();
                event.stopImmediatePropagation();
                const current = new URLSearchParams(location.search);
                const detail = new URLSearchParams({repo: current.get('repo') || '', hash: match[1]});
                if (current.has('view')) detail.set('view', current.get('view'));
                location.assign('/commit?' + detail);
            }, true);
        })()
        """#
        let view = browser.webView
        let controller = view.configuration.userContentController
        guard !controller.userScripts.contains(where: { $0.source == source }) else { return }
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
            forMainFrameOnly: true, in: .defaultClient))
        view.evaluateJavaScript(source, in: nil, in: .defaultClient, completionHandler: nil)
    }

    func graphRoot(_ workspace: Workspace, panel: UUID) -> String? {
        guard let surface = workspace.panels[panel] else { return nil }
        return defaults.dictionary(forKey: key(workspace.id) + ".graphRoots")?[surface.stableSurfaceId.uuidString] as? String
    }

    func isCurrentGraph(_ workspace: Workspace, panel: UUID) -> Bool {
        guard let browser = workspace.browserPanel(for: panel),
              let url = browser.currentURLForTabDuplication, url.scheme == "http",
              ["localhost", "127.0.0.1"].contains(url.host ?? "") else { return false }
        let roots = defaults.dictionary(forKey: key(workspace.id) + ".graphRoots")
        return roots?[browser.stableSurfaceId.uuidString] != nil && browser.displayTitle.lowercased() == "git-graph"
    }

    func showGraph(_ result: [String: String], target: DevKitContainerTarget?, in workspace: Workspace, source: UUID) -> Bool {
        guard self.target(workspace, source)?.container == target?.container,
              let pane = workspace.paneId(forPanelId: source),
              let root = result["root"], root.hasPrefix("/"),
              let raw = result["url"], var parts = URLComponents(string: raw),
              parts.scheme == "http", parts.host == "127.0.0.1", let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, (target == nil || parts.queryItems?.contains(where: { $0.name == "view" }) == true)
        else { return false }
        // gg may otherwise preselect the first child repository of a worktree.
        // A container session carries its own view key.
        var query = parts.queryItems ?? []
        if !query.contains(where: { $0.name == "repo" }) {
            query.append(URLQueryItem(name: "repo", value: ""))
            parts.queryItems = query
        }
        parts.host = "localhost"
        guard let url = parts.url else { return false }
        let indexKey = key(workspace.id) + ".graphRoots"
        var roots = defaults.dictionary(forKey: indexKey) as? [String: String] ?? [:]
        let placement = DevKitPreviewPlacement(workspace, from: pane)
        let ownerKey = key(workspace.id) + ".graphSourcePanes"
        var graphOwners = defaults.dictionary(forKey: ownerKey) as? [String: String] ?? [:]
        let controller = workspace.bonsplitController
        let livePanes = Set(controller.allPaneIds.map { $0.id.uuidString })
        let targetPane = placement.destination ?? pane
        let candidates = targetPane == pane ? [pane] : [targetPane, pane]
        let panelIDs = candidates.flatMap { controller.tabIds(inPane: $0) }.compactMap { workspace.panelIdFromSurfaceId($0) }
        let expectedView = parts.queryItems?.first { $0.name == "view" }?.value
        let expectedRepo = parts.queryItems?.first { $0.name == "repo" }?.value
        var graph: BrowserPanel?
        var obsolete: [UUID] = []
        for panelID in panelIDs {
            guard self.target(workspace, panelID)?.container == target?.container,
                  let panel = workspace.panels[panelID] else { continue }
            if let owner = graphOwners[panel.stableSurfaceId.uuidString], livePanes.contains(owner),
               owner != placement.context.id.uuidString { continue }
            let deferred = panel as? DeferredBrowserPanel
            guard panel is BrowserPanel || deferred != nil else { continue }
            let shown = (panel as? BrowserPanel)?.currentURLForTabDuplication
                ?? deferred?.sessionPanelSnapshot.browser?.urlString.flatMap { URL(string: $0) }
            let local = shown?.scheme == "http" && ["localhost", "127.0.0.1"].contains(shown?.host ?? "")
            let saved = roots[panel.stableSurfaceId.uuidString]
            let title = panel.displayTitle.lowercased()
            let namedGraph = title == "git-graph" || title == "git graph"
            let sameServer = local && shown?.port == port
            guard (local || shown == nil), saved != nil || (local && namedGraph) else { continue }
            if graph != nil {
                // Only retire extra overview tabs that nmux itself created. Pinned
                // graphs, commit details and manually opened browsers belong to the user.
                if saved != nil, namedGraph, local, ["", "/"].contains(shown?.path ?? "-"),
                   !workspace.isPanelPinned(panelID), !panel.isDirty {
                    obsolete.append(panelID)
                }
                continue
            }
            guard workspace.requestDeferredBrowserMaterialization(panelId: panelID, isVisibleInUI: true,
                    reason: "nmux.container.gitGraph"), let browser = workspace.browserPanel(for: panelID) else { return false }
            let items = shown.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems
            let shownView = items?.first { $0.name == "view" }?.value
            let shownRepo = items?.first { $0.name == "repo" }?.value
            if !sameServer || saved != root || expectedView != shownView || expectedRepo != shownRepo {
                browser.navigate(to: url)
            }
            placement.reveal(browser)
            graph = browser
        }
        if graph == nil {
            graph = placement.browser(url)
        }
        guard let browser = graph else { return false }
        installGraphTagClick(in: browser)
        for id in obsolete { _ = workspace.closePanel(id) }
        let live = Set(workspace.panels.values.map { $0.stableSurfaceId.uuidString })
        roots = roots.filter { live.contains($0.key) }
        roots[browser.stableSurfaceId.uuidString] = root
        defaults.set(roots, forKey: indexKey)
        graphOwners = graphOwners.filter { live.contains($0.key) }
        graphOwners[browser.stableSurfaceId.uuidString] = placement.context.id.uuidString
        defaults.set(graphOwners, forKey: ownerKey)
        if let tab = workspace.surfaceIdFromPanelId(browser.id) {
            controller.updateTab(tab, icon: .some("arrow.triangle.branch"))
        }
        assign(target, workspace: workspace, panel: browser.id)
        return true
    }

    private func openContainer(_ parent: DevKitContainerTarget, in workspace: Workspace, from anchor: UUID) {
        guard let pane = workspace.paneId(forPanelId: anchor) ?? workspace.bonsplitController.focusedPaneId else { return }
        let samePane = workspace.bonsplitController.tabIds(inPane: pane).compactMap { workspace.panelIdFromSurfaceId($0) }
        if let existing = ([anchor] + samePane + workspace.orderedPanelIds).first(where: {
            target(workspace, $0)?.container == parent.container && workspace.terminalPanel(for: $0) != nil
        }) {
            workspace.focusPanel(existing)
        } else {
            openTerminal(parent, workspace: workspace, in: pane, from: anchor)
        }
    }

    @discardableResult
    func inheritTerminal(in workspace: Workspace) -> Bool {
        guard let source = workspace.focusedPanelId, let target = target(workspace, source),
              let pane = workspace.paneId(forPanelId: source) else { return false }
        openTerminal(target, workspace: workspace, in: pane, from: source)
        return true
    }

    @discardableResult
    func openTerminal(_ parent: DevKitContainerTarget, workspace: Workspace, in pane: PaneID, from sourcePanel: UUID,
                      split: SurfaceSplitDirection? = nil, seededSplit: SurfaceSplitDirection? = nil,
                      focus: Bool = true) -> TerminalPanelCreationOutcome {
        var target = parent
        let session = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        target.session = session
        var cmd = ["docker", "exec", "-it", target.container]
        if target.program.hasSuffix("/nmux-guest") {
            cmd.append(target.program)
        } else {
            guard let worker = Bundle.main.url(forResource: "cmux-link", withExtension: nil, subdirectory: "devkit"),
                  let launch = try? String(contentsOf: worker, encoding: .utf8) else {
                error("コンテナ用ターミナルの起動ファイルを読み込めません。"); return .failed
            }
            cmd += ["python3", "-I", "-c", launch]
        }
        cmd += ["--terminal", session, "--workdir", target.root]
        if let previous = parent.session { cmd += ["--parent", previous] }
        let outcome: TerminalPanelCreationOutcome
        if workspace.usesSSHTui {
            // A browser preview is also a valid new-tab origin; find the same SSH machine's projection.
            let samePane = workspace.bonsplitController.tabIds(inPane: pane).compactMap { workspace.panelIdFromSurfaceId($0) }
            let ids = [sourcePanel] + samePane + workspace.orderedPanelIds
            guard let sourceID = ids.first(where: { id in
                guard workspace.terminalPanel(for: id) != nil,
                      let placement = workspace.cloudTerminalSourcePlacement(forPanel: id) else { return false }
                return placement.machine.isSSH && (placement.remoteWorkspaceID != nil || placement.pendingCreation != nil)
            }), let source = workspace.cloudTerminalSourcePlacement(forPanel: sourceID) else {
                error("SSH ターミナルが再接続してからもう一度開いてください"); return .failed
            }
            let destination = split.map { SurfaceDestination.split(workspaceID: workspace.id, paneID: pane.id.uuidString, direction: $0) }
                ?? .tab(workspaceID: workspace.id, paneID: pane.id.uuidString, index: nil)
            outcome = workspace.routeCloudPaneTerminalCreate(source: source, sourcePanelID: sourceID,
                destination: destination, focus: focus, splitDirection: seededSplit,
                pendingPane: seededSplit == nil ? nil : pane, commandOverride: cmd)
        } else {
            let panelID = UUID()
            let pty = Workspace.defaultSSHPTYSessionID(workspaceId: workspace.id, panelId: panelID)
            let command = cmd.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            let attach = workspace.remotePTYAttachStartupCommand(sessionID: pty, remoteCommand: command, requireExisting: false)
            if let split {
                outcome = workspace.newTerminalSplitOutcome(from: sourcePanel,
                    orientation: split == .left || split == .right ? .horizontal : .vertical,
                    insertFirst: split == .left || split == .up, focus: focus, initialCommand: attach,
                    remotePTYSessionID: pty, inheritStartupWork: false)
            } else {
                let panel = workspace.newTerminalSurface(inPane: pane, focus: focus, initialCommand: attach,
                    remotePTYSessionID: pty, restoredSurfaceId: panelID)
                outcome = panel.map(TerminalPanelCreationOutcome.created) ?? .failed
            }
        }
        if let panel = outcome.panel {
            assign(target, workspace: workspace, panel: panel.id)
        } else if case .failed = outcome {
            error("コンテナのタブを作成できません")
        }
        return outcome
    }
}
