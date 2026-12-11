
import CmuxFoundation
import SwiftUI

struct DevKitGitChanges {
    struct File: Identifiable {
        let path: String
        let status: String
        let originalPath: String?
        var id: String { path }
        var deleted: Bool { status == "D " || status.last == "D" || status == "DD" }
    }

    let root: String
    let files: [File]

    // Both commands run in the selected filesystem. Porcelain v1 paths are
    // repo-relative even when git -C starts in a subdirectory.
    static let statusScript = #"""
    export LC_ALL=C GIT_OPTIONAL_LOCKS=0
    case "$1" in
        '~') dir=$HOME ;;
        '~/'*) dir=$HOME/${1#??} ;;
        /*) dir=$1 ;;
        *) echo '作業ディレクトリを取得できません。' >&2; exit 1 ;;
    esac
    git -C "$dir" rev-parse --show-toplevel && printf '\000' &&
        exec git -C "$dir" status --porcelain=v1 -z --untracked-files=all
    """#

    static func parse(_ stream: String) throws -> Self {
        var records = stream.split(separator: "\0", omittingEmptySubsequences: false).makeIterator()
        guard var root = records.next(), root.hasPrefix("/"), root.last == "\n" else {
            throw FileExplorerError.sshCommandFailed("Git のリポジトリを判定できませんでした。")
        }
        root.removeLast()
        var files: [File] = []
        while let record = records.next(), !record.isEmpty {
            let bytes = record.utf8
            let code = String(decoding: bytes.prefix(2), as: UTF8.self)
            guard bytes.count >= 4, bytes.dropFirst(2).first == 32 else {
                throw FileExplorerError.sshCommandFailed("Git の変更一覧を読み取れませんでした。")
            }
            let path = String(decoding: bytes.dropFirst(3), as: UTF8.self)
            let original = code.contains("R") || code.contains("C") ? records.next().map(String.init) : nil
            files.append(File(path: path, status: code, originalPath: original))
        }
        return Self(root: String(root), files: files)
    }

    static func read(location: DevKitGitGraph.Location, remote: WorkspaceRemoteConfiguration?,
                     guest: DevKitContainerTarget?) async throws -> Self? {
        var directory = location.directory
        if let remote {
            guard remote.transport == .ssh else {
                throw FileExplorerError.sshCommandFailed("この接続では Git の変更一覧を表示できません。")
            }
            guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
            if let guest, location.guestSession != nil {
                directory = try await DevKitGuestFiles.currentDirectory(guest: guest, remote: remote)
            }
        }
        try Task.checkCancellation()
        let args = ["-c", statusScript, "nmux-git", directory]
        let result: CommandResult
        if let remote {
            let command = ((guest.map { ["docker", "exec", $0.container] } ?? []) + ["sh"] + args)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            let ssh = remote.batchSSHCommandArguments(command: command, effectiveSSHOptions: remote.sshOptions)
            let env = remote.sshProcessEnvironment(inheriting: ProcessInfo.processInfo.environment)
            result = await CommandRunner(environment: env).run(directory: "/", executable: "/usr/bin/ssh", arguments: ssh, timeout: 20)
        } else {
            result = await CommandRunner().run(directory: "/", executable: "/bin/sh", arguments: args, timeout: 20)
        }
        try Task.checkCancellation()
        if result.exitStatus == 128, result.stderr?.hasPrefix("fatal: not a git repository") == true { return nil }
        guard result.exitStatus == 0, let output = result.stdout else {
            if result.timedOut { throw FileExplorerError.sshCommandFailed("Git の応答がタイムアウトしました。") }
            let detail = (result.executionError ?? result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw FileExplorerError.sshCommandFailed(detail.isEmpty ? "Git の変更一覧を取得できませんでした。" : detail)
        }
        return try parse(output)
    }
}

struct DevKitGitSidebar: View {
    @ObservedObject var workspace: Workspace
    let remote: WorkspaceRemoteConfiguration?
    let guest: DevKitContainerTarget?
    let openFile: (String) -> Void

    private struct Query: Equatable {
        let source: UUID?
        let location: DevKitGitGraph.Location?
        let remote: WorkspaceRemoteConfiguration?
        let guest: DevKitContainerTarget?
        let revision: Int
    }

    private enum Result {
        case repository(DevKitGitChanges)
        case message(String)
    }

    @State private var revision = 0
    @State private var lastQuery: Query?
    @State private var result: Result?

    var body: some View {
        let source = workspace.focusedPanelId
        let query = Query(source: source, location: source.flatMap {
            DevKitGitGraph.location(in: workspace, source: $0, group: guest)
        }, remote: remote, guest: guest, revision: revision)
        let displayed = lastQuery == query ? result : nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if case .repository(let changes) = displayed {
                    Text(verbatim: (changes.root as NSString).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).help(changes.root)
                } else { Text("Git") }
                Spacer(minLength: 0)
                Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("再読み込み").accessibilityLabel("再読み込み")
                if case .repository(let changes) = displayed {
                    Button {
                        guard workspace.focusedPanelId == query.source else { return }
                        DevKitGitGraph.open(workspace: workspace, window: workspace.owningTabManager?.window, repository: changes.root)
                    } label: { DevKitBranchGlyph().frame(width: 17, height: 17).contentShape(Rectangle()) }
                    .help("Git Graph を開く").accessibilityLabel("Git Graph を開く")
                    .accessibilityIdentifier("nmux.git.openGraph")
                }
            }
            .font(.callout.weight(.semibold)).buttonStyle(.plain).padding(.horizontal, 12).frame(height: 32)
            Divider()
            switch displayed {
            case .repository(let changes):
                if changes.files.isEmpty {
                    message("未コミットの変更はありません。")
                } else {
                    Text("未コミットの変更 (\(changes.files.count))")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(changes.files) { file in
                                let path = (changes.root as NSString).appendingPathComponent(file.path)
                                Button { openFile(path) } label: {
                                    HStack(spacing: 8) {
                                        Text(verbatim: file.status).font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary).frame(width: 20)
                                        Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10).frame(minHeight: 24).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).disabled(file.deleted)
                                .help(file.originalPath.map { $0 + " → " + file.path } ?? path)
                            }
                        }
                    }
                }
            case .message(let text): message(text)
            case nil: ProgressView().controlSize(.small).padding(12)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: query) {
            guard let location = query.location else {
                lastQuery = query
                result = .message("このタブの作業ディレクトリを取得できません。")
                return
            }
            while !Task.isCancelled {
                let next: Result
                do {
                    if let changes = try await DevKitGitChanges.read(location: location, remote: query.remote, guest: query.guest) {
                        next = .repository(changes)
                    } else { next = .message("このディレクトリは Git リポジトリの外です。") }
                } catch { next = .message(error.localizedDescription) }
                guard !Task.isCancelled else { return }
                lastQuery = query
                result = next
                do { try await Task.sleep(for: .seconds(remote == nil ? 4 : 8)) } catch { return }
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
}
