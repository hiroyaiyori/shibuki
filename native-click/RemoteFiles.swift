import CmuxCloud
import CmuxTerminalCore
import SwiftUI

/// The file list belongs to the selected SSH host or Docker instance. Preview tabs
/// keep their origin, so selecting a file leaves the directory tree in place.
struct DevKitRemoteFiles: View {
    @ObservedObject var workspace: Workspace
    let remote: WorkspaceRemoteConfiguration?
    let guest: DevKitContainerTarget?
    @Binding var root: String?
    @Binding var query: String
    let showsGit: Bool
    var directoryPanelID: UUID? = nil
    @State private var generation = 0
    @State private var previewTask: Task<Void, Never>?
    @State private var pendingPath: String?
    @State private var lastFileClick: TimeInterval?
    @State private var message: String?

    private var provider: SSHFileExplorerProvider? {
        guard let remote else { return nil }
        return SSHFileExplorerProvider(destination: remote.destination, port: remote.port,
            identityFile: remote.identityFile, sshOptions: remote.fileOperationSSHOptions,
            displayTarget: remote.displayTarget, homePath: "", isAvailable: true)
    }

    var body: some View {
        Group {
            if showsGit {
                DevKitGitSidebar(workspace: workspace, remote: remote, guest: guest, openFile: open)
            } else {
                fileList
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let message {
                Text(verbatim: message).font(.caption).padding(6)
                    .background(.regularMaterial).allowsHitTesting(false)
            }
        }
        .onDisappear { previewTask?.cancel(); pendingPath = nil }
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("ファイル内を検索", text: $query)
                    .textFieldStyle(.plain).accessibilityLabel("ファイル内を検索")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .help("検索をクリア").accessibilityLabel("検索をクリア")
                }
                Button {
                    if let root { self.root = (root as NSString).deletingLastPathComponent }
                } label: { Image(systemName: "arrow.up") }
                .disabled(root == nil || root == "/").help("親フォルダへ")
                Button { generation += 1 } label: { Image(systemName: "arrow.clockwise") }.help("再読み込み")
            }
            .buttonStyle(.plain).padding(.horizontal, 12).frame(height: 30)
            Text(verbatim: (guest?.name ?? remote?.displayTarget ?? "Mac") + " · " + (root ?? "…"))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 12).help(root ?? "")
            ScrollView {
                if let root {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        DevKitDirectoryRows(path: root, list: list, open: open)
                            .id(root).padding(6)
                    } else {
                        DevKitFileMatches(root: root, query: query, remote: remote, guest: guest, open: open)
                            .id(root).padding(6)
                    }
                }
            }.id(generation)
        }
        .task(id: generation) {
            guard root == nil else { return }
            do {
                let suggested: String?
                if let guest, let remote {
                    suggested = await DevKitGuestFiles.startingDirectory(guest: guest, remote: remote)
                } else if remote != nil {
                    suggested = workspace.trustedRemoteCurrentDirectory
                } else {
                    suggested = workspace.focusedPanelId.flatMap { workspace.panelDirectories[$0] } ?? workspace.currentDirectory
                }
                let start: String
                if let suggested, suggested.hasPrefix("/") { start = suggested }
                else { start = try await provider?.resolveHomePath() ?? NSHomeDirectory() }
                try Task.checkCancellation()
                guard root == nil else { return }
                root = start
                message = nil
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func list(_ path: String) async throws -> [FileExplorerEntry] {
        if remote == nil { return try await LocalFileExplorerProvider().listDirectory(path: path, showHidden: false) }
        guard let remote, let provider else { throw FileExplorerError.providerUnavailable }
        guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
        if let guest {
            return try await DevKitGuestFiles.list(path, guest: guest, remote: remote)
        }
        return try await provider.listDirectory(path: path, showHidden: false)
    }

    private func open(_ path: String) {
        // The first release already activates the file. A second release in
        // the same double-click must not activate a row now under the pointer.
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown {
            if event.clickCount == 2, let lastFileClick,
               event.timestamp >= lastFileClick,
               event.timestamp - lastFileClick <= NSEvent.doubleClickInterval { return }
            lastFileClick = event.timestamp
        }
        if let directoryPanelID, workspace.focusedPanelId != directoryPanelID {
            workspace.focusPanel(directoryPanelID)
        }
        guard pendingPath != path, let pane = workspace.bonsplitController.focusedPaneId else { return }
        previewTask?.cancel()
        pendingPath = nil
        message = nil
        let previews = DevKitPreviews.shared
        let origin = guest?.container ?? provider?.remoteIdentity ?? "local"
        guard remote == nil || !ManagedFileTransferPolicy.isDisabled else {
            message = ManagedFileTransferPolicy.refusalError().localizedDescription
            return
        }
        if remote == nil {
            if previews.focusExisting(workspace, pane: pane, origin: origin, path: path) { return }
            if let panel = DevKitPreviewPlacement(workspace, from: pane).file(path) {
                previews.opened(panel.id, in: workspace, origin: origin, path: path)
            }
            return
        }
        guard let provider, let remote else { return }
        let source = workspace.focusedPanelId
        pendingPath = path
        previewTask = Task { @MainActor in
            defer { if !Task.isCancelled { pendingPath = nil } }
            do {
                message = "読み込み中…"
                let entry = try await DevKitGuestFiles.locate([path], guest: guest, remote: remote)
                try await DevKitRemotePreview.open(entry, guest: guest, remote: remote,
                    provider: provider, workspace: workspace, pane: pane) {
                    workspace.focusedPanelId == source && workspace.remoteConfiguration == remote
                }
                if !Task.isCancelled { message = nil }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}

private struct DevKitDirectoryRows: View {
    let path: String
    let list: (String) async throws -> [FileExplorerEntry]
    let open: (String) -> Void
    @State private var entries: [FileExplorerEntry]?
    @State private var expanded = Set<String>()
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            if let entries {
                if entries.isEmpty { Text("空のフォルダ").foregroundStyle(.secondary).font(.caption) }
                ForEach(entries, id: \.path) { entry in
                    Button {
                        if entry.isDirectory {
                            if !expanded.insert(entry.path).inserted { expanded.remove(entry.path) }
                        } else { open(entry.path) }
                    } label: {
                        HStack(spacing: 5) {
                            if entry.isDirectory {
                                Image(systemName: expanded.contains(entry.path) ? "chevron.down" : "chevron.right")
                                    .font(.caption2).frame(width: 9)
                            } else { Spacer().frame(width: 9) }
                            Image(systemName: entry.isDirectory ? "folder" : "doc")
                            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }.frame(minHeight: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(entry.path)
                    if expanded.contains(entry.path) {
                        DevKitDirectoryRows(path: entry.path, list: list, open: open)
                            .padding(.leading, 10)
                    }
                }
            } else if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(.secondary)
                Button("再試行") { attempt += 1 }.font(.caption)
            } else { ProgressView().controlSize(.small) }
        }
        .task(id: attempt) {
            guard entries == nil else { return }
            error = nil
            do {
                let result = try await list(path)
                try Task.checkCancellation()
                entries = result.sorted {
                    if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

/// Terminal clicks and the File tree share the same remote preview and pane placement.
@MainActor
enum DevKitRemotePreview {
    struct Entry: Decodable {
        let path: String
        let directory: Bool
    }

    private static let cache = CloudFilePreviewCache()
    private static let streamingExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mp3", "m4a", "wav"]

    static func open(_ entry: Entry, guest: DevKitContainerTarget?, remote: WorkspaceRemoteConfiguration,
                     provider: SSHFileExplorerProvider, workspace: Workspace, pane: PaneID,
                     isCurrent: @MainActor () -> Bool) async throws {
        let path = entry.path
        let origin = guest?.container ?? provider.remoteIdentity
        let previews = DevKitPreviews.shared
        func active() -> Bool {
            !Task.isCancelled && !ManagedFileTransferPolicy.isDisabled && isCurrent()
                && !workspace.isRetiredFromOwningTabManager && workspace.owningTabManager?.selectedTabId == workspace.id
        }
        guard active() else { return }
        if entry.directory {
            guard DevKitDirectory.open(path, in: workspace, from: pane, remote: remote, guest: guest) else {
                throw FileExplorerError.providerUnavailable
            }
            return
        }
        guard !previews.focusExisting(workspace, pane: pane, origin: origin, path: path) else { return }
        let id: UUID
        if let guest, guest.port > 0, streamingExtensions.contains((path as NSString).pathExtension.lowercased()) {
            guard let ticket = guest.preview.url(workspace: workspace.id, paths: [path]) else {
                throw FileExplorerError.providerUnavailable
            }
            let url = try await DevKitGuestFiles.resolveTicket(ticket, remote: remote, filesOnly: true)
            guard active(), !previews.focusExisting(workspace, pane: pane, origin: origin, path: path) else { return }
            guard let browser = DevKitPreviewPlacement(workspace, from: pane).browser(url) else {
                throw FileExplorerError.providerUnavailable
            }
            id = browser.id
            workspace.setPanelCustomTitle(panelId: id, title: (path as NSString).lastPathComponent,
                propagateToRemoteTmux: false, propagateToCloud: false)
        } else {
            let download: any RemoteFileExplorerProvider
            if let guest { download = DevKitGuestPreviewProvider(guest: guest, remote: remote, ssh: provider) }
            else { download = provider }
            let lease = try await cache.materialize(path: path, provider: download)
            guard active(), !previews.focusExisting(workspace, pane: pane, origin: origin, path: path) else { return }
            guard let panel = DevKitPreviewPlacement(workspace, from: pane).file(lease.url.path) else {
                throw FileExplorerError.providerUnavailable
            }
            panel.cloudPreviewLease = lease
            panel.enableRemoteEditing(connection: provider.connection, container: guest?.container, provider: download)
            id = panel.id
        }
        if let guest { DevKitContainerGroups.shared.assign(guest, workspace: workspace, panel: id) }
        previews.opened(id, in: workspace, origin: origin, path: path)
    }
}

/// A read-only provider for private preview copies from one immutable Docker instance.
private final class DevKitGuestPreviewProvider: RemoteFileExplorerProvider {
    let guest: DevKitContainerTarget
    let remote: WorkspaceRemoteConfiguration
    let ssh: SSHFileExplorerProvider
    init(guest: DevKitContainerTarget, remote: WorkspaceRemoteConfiguration, ssh: SSHFileExplorerProvider) {
        self.guest = guest
        self.remote = remote
        self.ssh = ssh
    }

    var homePath: String { guest.home }
    var isAvailable: Bool { ssh.isAvailable }
    nonisolated var remoteIdentity: String { ssh.remoteIdentity + "/docker/" + guest.container }
    nonisolated var displayTarget: String { guest.name }
    nonisolated func resolveHomePath() async throws -> String { guest.home }
    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        try await DevKitGuestFiles.list(path, guest: guest, remote: remote)
    }
    nonisolated func downloadFile(path: String, to localURL: URL) async throws {
        guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
        let reader: [String]
        if guest.program.hasSuffix("/nmux-guest") {
            reader = [guest.program, "--download", path]
        } else {
            // Existing Python-backed sessions already have an interpreter. Stream a
            // regular file to the same read-only cache as the static guest helper.
            let copy = """
            import os, shutil, stat, sys
            with os.fdopen(os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as f:
                if not stat.S_ISREG(os.fstat(f.fileno()).st_mode): sys.exit(1)
                shutil.copyfileobj(f, sys.stdout.buffer)
            """
            reader = ["python3", "-I", "-c", copy, path]
        }
        let command = (["docker", "exec", guest.container] + reader)
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        try await ProcessSSHFileExplorerTransport.download(command: command, connection: ssh.connection, to: localURL)
    }
}

enum DevKitGuestFiles {
    private struct Entry: Decodable { let name: String; let directory: Bool }

    static func startingDirectory(guest: DevKitContainerTarget, remote: WorkspaceRemoteConfiguration) async -> String {
        (try? await currentDirectory(guest: guest, remote: remote)) ?? guest.root
    }

    static func currentDirectory(guest: DevKitContainerTarget, remote: WorkspaceRemoteConfiguration) async throws -> String {
        guard let session = guest.session else { return guest.root }
        guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
        let data = try await request("cwd", [guest.container, guest.program, session], remote: remote)
        let path = try JSONDecoder().decode(String.self, from: data)
        guard path.hasPrefix("/") else { throw FileExplorerError.sshCommandFailed("コンテナの作業ディレクトリを取得できません。") }
        return path
    }

    static func list(_ path: String, guest: DevKitContainerTarget,
                     remote: WorkspaceRemoteConfiguration) async throws -> [FileExplorerEntry] {
        let data = try await request("files", [guest.container, path, guest.program], remote: remote)
        try Task.checkCancellation()
        return try JSONDecoder().decode([Entry].self, from: data).map {
            FileExplorerEntry(name: $0.name, path: (path as NSString).appendingPathComponent($0.name), isDirectory: $0.directory)
        }
    }

    static func locate(_ paths: [String], guest: DevKitContainerTarget?,
                       remote: WorkspaceRemoteConfiguration) async throws -> DevKitRemotePreview.Entry {
        guard !paths.isEmpty else { throw FileExplorerError.providerUnavailable }
        let data = try await request("locate", [guest?.container ?? ""] + Array(paths.prefix(12)), remote: remote)
        try Task.checkCancellation()
        guard let entry = try JSONDecoder().decode(DevKitRemotePreview.Entry?.self, from: data),
              entry.path.hasPrefix("/") else { throw FileExplorerError.providerUnavailable }
        return entry
    }

    static func terminalEntry(tokens: [String], guest: DevKitContainerTarget?, directory: String?,
                              remote: WorkspaceRemoteConfiguration, provider: SSHFileExplorerProvider) async throws -> DevKitRemotePreview.Entry {
        let resolver = RemoteTerminalPathResolver()
        let host = String(remote.destination.split(separator: "@").last ?? "")
        var cwd = guest?.root ?? directory
        var home = guest?.home
        if let guest, let session = guest.session {
            let marker = "/.nmux-cwd-" + UUID().uuidString
            let unresolved = resolver.candidates(tokens: tokens, workingDirectory: marker, homeDirectory: home, remoteHost: host)
            if unresolved.contains(where: { $0.hasPrefix(marker + "/") }) {
                // A restored session can lose its cwd. Keep absolute candidates usable.
                let data = try? await request("cwd", [guest.container, guest.program, session], remote: remote)
                try Task.checkCancellation()
                cwd = data.flatMap { try? JSONDecoder().decode(String.self, from: $0) }
            }
        } else if guest == nil {
            let relativeHome = cwd == "~" || cwd?.hasPrefix("~/") == true
            if relativeHome || tokens.contains(where: { $0.contains("~") }) {
                home = try await provider.resolveHomePath()
                if relativeHome, let directory = cwd {
                    cwd = resolver.candidates(tokens: [directory], workingDirectory: nil,
                                              homeDirectory: home, remoteHost: host).first
                }
            }
        }
        let paths = resolver.candidates(tokens: tokens, workingDirectory: cwd, homeDirectory: home, remoteHost: host)
        return try await locate(paths, guest: guest, remote: remote)
    }

    /// Resolve the signed ticket on its SSH host before opening a panel. A word
    /// selected in terminal output generally has no corresponding file.
    static func resolveTicket(_ ticket: URL, remote: WorkspaceRemoteConfiguration, filesOnly: Bool) async throws -> URL {
        guard let port = ticket.port else { throw FileExplorerError.providerUnavailable }
        let data = try await request(filesOnly ? "resolve-file" : "resolve-ticket", [String(port), ticket.path], remote: remote)
        try Task.checkCancellation()
        guard let path = try JSONDecoder().decode(String?.self, from: data),
              let target = URL(string: path, relativeTo: ticket)?.absoluteURL,
              target.scheme == ticket.scheme, target.host == ticket.host, target.port == port
        else { throw FileExplorerError.providerUnavailable }
        return target
    }

    private static func request(_ mode: String, _ arguments: [String], remote: WorkspaceRemoteConfiguration) async throws -> Data {
        guard let script = Bundle.main.url(forResource: "container_groups", withExtension: "py", subdirectory: "devkit")
        else { throw FileExplorerError.providerUnavailable }
        let task = Process()
        let ssh = remote.batchSSHCommandArguments(command: "", effectiveSSHOptions: remote.sshOptions)
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script.path, mode, remote.destination] + arguments
        var env = remote.sshProcessEnvironment(inheriting: ProcessInfo.processInfo.environment)
        env["NMUX_GRAPH_SSH"] = String(decoding: try JSONEncoder().encode(Array(ssh.dropLast())), as: UTF8.self)
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        task.environment = env
        // The Python helper emits JSON on success and a diagnostic on failure.
        // Directory listings can exceed the short limit used for process logs.
        let pipe = Pipe()
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = pipe
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try task.run()
                    let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
                    task.waitUntilExit()
                    if task.terminationStatus != 0 {
                        throw FileExplorerError.sshCommandFailed(String(decoding: bytes, as: UTF8.self))
                    }
                    continuation.resume(returning: bytes)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

private struct DevKitFileMatches: View {
    let root: String
    let query: String
    let remote: WorkspaceRemoteConfiguration?
    let guest: DevKitContainerTarget?
    let open: (String) -> Void
    @State private var controller = FileSearchController()
    @State private var snapshot = FileSearchSnapshot.empty

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        LazyVStack(alignment: .leading, spacing: 4) {
            if snapshot.query == term {
                switch snapshot.status {
                case .noMatches: Text("一致する行はありません").foregroundStyle(.secondary)
                case .failed(let message): Text(verbatim: message).foregroundStyle(.secondary)
                case .limited(let count): Text("先頭 \(count) 件を表示").foregroundStyle(.secondary)
                default: EmptyView()
                }
                ForEach(Array(snapshot.results.enumerated()), id: \.offset) { _, hit in
                    Button { open(hit.path) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: hit.relativePath + ":" + String(hit.lineNumber))
                                .font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: hit.preview).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(hit.path + ":" + String(hit.lineNumber))
                }
            }
            if snapshot.query != term || snapshot.isSearching { ProgressView().controlSize(.small) }
        }
        .task(id: query) {
            controller.cancel(clear: true)
            do {
                try await Task.sleep(nanoseconds: 220_000_000)
                controller.onSnapshotChanged = { snapshot = $0 }
                guard let remote else {
                    controller.search(query: term, rootPath: root, isLocal: true)
                    return
                }
                guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
                guard let script = Bundle.main.url(forResource: "sidebar_search", withExtension: "py", subdirectory: "devkit")
                    else { throw FileExplorerError.providerUnavailable }
                let ssh = remote.batchSSHCommandArguments(command: "", effectiveSSHOptions: remote.sshOptions)
                let args = try JSONEncoder().encode(Array(ssh.dropLast()))
                let command = FileSearchRipgrepExecutable(url: URL(fileURLWithPath: "/usr/bin/python3"),
                    prefixArguments: ["-I", script.path, String(decoding: args, as: UTF8.self), guest?.container ?? ""])
                controller.search(query: term, rootPath: root, scope: .unsupported, contentRevision: 0, command: command,
                    environment: remote.sshProcessEnvironment(inheriting: ProcessInfo.processInfo.environment))
            } catch {
                if !Task.isCancelled {
                    snapshot = FileSearchSnapshot(query: term, results: [], status: .failed(error.localizedDescription), isSearching: false)
                }
            }
        }
        .onDisappear {
            controller.onSnapshotChanged = nil
            controller.cancel(clear: true)
        }
    }
}
