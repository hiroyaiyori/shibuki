
enum DevKitGitGraph {
    static func isManagedAction(id: String?, command: String?) -> Bool {
        guard id == "cmux-devkit.graph", let command else { return false }
        let pattern = #"\A"\$HOME/\.local/share/cmux-devkit/action" --client [0-9a-f]{32} --palette graph && exit\z"#
        return command.range(of: pattern, options: .regularExpression) != nil
    }

    /// The retired viewer stored its own title and a private loopback URL in session files.
    static func isRetiredViewer(title: String?, urlString: String?) -> Bool {
        guard title == "Git Graph", let urlString, let url = URLComponents(string: urlString),
              url.scheme == "http", ["localhost", "127.0.0.1"].contains(url.host ?? ""),
              url.port != nil, url.user == nil, url.password == nil, ["", "/"].contains(url.path),
              let items = url.queryItems, !items.contains(where: { $0.name == "repo" }),
              let view = items.first(where: { $0.name == "view" })?.value else { return false }
        return view.utf8.count == 48 && view.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func process(workspace: UUID, script: URL, cli: URL, socket: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--workspace", workspace.uuidString, "graph", "--show", "--nmux"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CMUX_SOCKET")
        environment["CMUX_SOCKET_PATH"] = socket
        environment["CMUX_DEVKIT_CLI"] = cli.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Use the selected document or graph's repository, or the owning terminal's cwd.
    /// A live guest shell resolves its session cwd on the SSH host.
    struct Location: Equatable {
        let directory: String
        let guestSession: String?
    }

    @MainActor
    static func location(in workspace: Workspace, source: UUID, group: DevKitContainerTarget?) -> Location? {
        let panel = workspace.panels[source]
        let file = panel as? FilePreviewPanel
        let document = file?.cloudPreviewRemotePath ?? (workspace.remoteConfiguration == nil
            ? (file?.filePath ?? (panel as? MarkdownPanel)?.filePath) : nil)
        if let path = DevKitPreviews.shared.directory(for: source, in: workspace)
            ?? document.map({ ($0 as NSString).deletingLastPathComponent })
            ?? DevKitContainerGroups.shared.graphRoot(workspace, panel: source) {
            return Location(directory: path, guestSession: nil)
        }
        let cwd = workspace.resolvedTerminalStartupWorkingDirectory(
            requestedWorkingDirectory: nil, sourcePanelId: source, preserveExact: true)
        if let group {
            let prefix = group.root.hasSuffix("/") ? group.root : group.root + "/"
            return Location(directory: cwd.flatMap { $0.hasPrefix(prefix) ? $0 : nil } ?? group.root,
                            guestSession: group.session)
        }
        guard let cwd, !cwd.isEmpty else { return nil }
        return Location(directory: cwd, guestSession: nil)
    }

    @MainActor private static var latestRequest: [UUID: UUID] = [:]

    @MainActor
    static func open(workspace: Workspace, window: NSWindow?, repository: String? = nil) {
        let id = workspace.id
        if let remote = workspace.remoteConfiguration, remote.transport != .ssh {
            showError("Git Graph はローカルまたは SSH ワークスペースで開けます", window: window)
            return
        }
        guard let source = workspace.focusedPanelId, let pane = workspace.paneId(forPanelId: source) else { return }
        if DevKitContainerGroups.shared.isCurrentGraph(workspace, panel: source) { return }
        let group = DevKitContainerGroups.shared.target(workspace, source)
        let location = repository.map { Location(directory: $0, guestSession: nil) }
            ?? Self.location(in: workspace, source: source, group: group)
        let requestID = UUID()
        latestRequest[pane.id] = requestID
        guard let location else {
            latestRequest.removeValue(forKey: pane.id)
            showError("このタブの作業ディレクトリを取得できません。対象のターミナルから ⌘G を押してください。", window: window)
            return
        }
        let script = Bundle.main.url(forResource: "cli", withExtension: "py", subdirectory: "devkit")
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/shibuki DevKit.app/Contents/Resources/devkit/cli.py")
        let cli = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/cmux")
        let socket = TerminalController.shared.activeSocketPath(preferredPath: SocketControlSettings.socketPath())
        let process = Self.process(workspace: id, script: script, cli: cli, socket: socket)
        var env = process.environment ?? [:]
        env["NMUX_GROUPED"] = DevKitContainerGroups.shared.grouped(workspace) ? "1" : nil
        env["NMUX_GRAPH_SURFACE"] = source.uuidString
        env["NMUX_GRAPH_NATIVE_TABS"] = "1"
        env["NMUX_GRAPH_GUEST"] = group?.container
        env["NMUX_GRAPH_PROGRAM"] = group?.program
        env["NMUX_GRAPH_SESSION"] = location.guestSession
        env.removeValue(forKey: "NMUX_GRAPH_SSH")
        if let remote = workspace.remoteConfiguration {
            env = remote.sshProcessEnvironment(inheriting: env)
            let args = remote.batchSSHCommandArguments(command: "", effectiveSSHOptions: remote.sshOptions)
            // The final (empty) remote command is supplied by the bundled graph launcher.
            if let data = try? JSONEncoder().encode(Array(args.dropLast())) {
                env["NMUX_GRAPH_SSH"] = String(decoding: data, as: UTF8.self)
            }
        }
        env["NMUX_GRAPH_CWD"] = location.directory
        process.environment = env
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let output = ProcessOutputCollector(stdout: stdout, stderr: stderr)
        output.start()
        process.terminationHandler = { [weak window] task in
            let message = output.finish()
            Task { @MainActor in
                guard latestRequest[pane.id] == requestID else { return }
                latestRequest.removeValue(forKey: pane.id)
                guard !workspace.isRetiredFromOwningTabManager, workspace.focusedPanelId == source,
                      workspace.paneId(forPanelId: source) == pane else { return }
                if task.terminationStatus != 0 {
                    showError(message, window: window)
                } else {
                    guard let line = message.split(separator: "\n").last,
                          let result = try? JSONDecoder().decode([String: String].self, from: Data(line.utf8)),
                          DevKitContainerGroups.shared.showGraph(result, target: group, in: workspace, source: source) else {
                        showError("操作元のペインで履歴タブを開けませんでした", window: window)
                        return
                    }
                }
            }
        }
        do {
            try process.run()
        } catch {
            output.cancel()
            latestRequest.removeValue(forKey: pane.id)
            showError(error.localizedDescription, window: window)
        }
    }

    @MainActor
    private static func showError(_ message: String, window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "Git Graph を開けませんでした"
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
