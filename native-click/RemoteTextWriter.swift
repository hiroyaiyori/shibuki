
import CryptoKit

/// Binds writes to the SSH connection and optional container used to open the file.
struct RemoteTextWriter: Sendable {
    let container: String?
    let transfer: @Sendable (_ command: String, _ input: FileHandle) async throws -> Void

    init(connection: SSHFileExplorerConnection, container: String?) {
        self.container = container
        transfer = { command, input in
            try await ProcessSSHFileExplorerTransport.writeRemoteText(connection: connection, command: command, input: input)
        }
    }

    @concurrent
    func save(lease: CloudFilePreviewLease, original: String, edited: String, encoding: String.Encoding) async throws {
        guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
        let path = lease.remotePath
        guard path.hasPrefix("/"), !path.contains("\0") else { throw FileExplorerError.providerUnavailable }
        let baseline = try Data(contentsOf: lease.url)
        guard let cached = String(data: baseline, encoding: encoding), cached.utf8.elementsEqual(original.utf8) else {
            throw RemoteTextSaveError.changed
        }
        let data = try Self.encode(edited, like: baseline, encoding: encoding)
        let name = URL(fileURLWithPath: path).lastPathComponent
        let lockKey = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        let program = container.map { ["docker", "exec", "-i", $0] } ?? []
        let args = program + ["sh", "-c", Self.replaceFile, "nmux-save", String(data.count), String(baseline.count), lockKey]
        let command = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            + " " + ProcessSSHFileExplorerTransport.remoteShellPathWord(path)

        // The lease directory is private and the payload never appears in process arguments.
        let scratch = lease.url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let payload = data + baseline
        try payload.write(to: scratch, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = try FileHandle(forReadingFrom: scratch)
        defer { try? input.close() }
        try Task.checkCancellation()
        try await transfer(command, input)
        try data.write(to: lease.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: lease.url.path)
    }

    private static func encode(_ text: String, like baseline: Data, encoding: String.Encoding) throws -> Data {
        var prefix = Data()
        var output = encoding
        if encoding == .utf16 {
            let littleEndian = baseline.starts(with: [0xff, 0xfe])
            output = littleEndian ? .utf16LittleEndian : .utf16BigEndian
            if littleEndian || baseline.starts(with: [0xfe, 0xff]) { prefix = baseline.prefix(2) }
        }
        guard let body = text.data(using: output, allowLossyConversion: false) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return prefix + body
    }

    // Both snapshots arrive via stdin. A short upload never reaches the rename.
    // Comparing bytes on the target also supports retry after a lost SSH acknowledgement.
    static let replaceFile = #"""
    set -eu
    umask 077
    new_length=$1
    old_length=$2
    file=$4
    dir=${file%/*}/
    lock="$dir.nmux-write-$3.lock"
    fail() { echo "$2" >&2; exit "$1"; }
    regular() { [ -f "$file" ] && [ ! -L "$file" ] && [ -w "$file" ]; }
    regular || fail 72 "The remote path must be an existing writable regular file."
    tmp=$(mktemp -d "$dir.nmux-edit.XXXXXXXX")
    locked=0
    cleanup() {
        if [ "$locked" = 1 ]; then rmdir "$lock"; fi
        rm -rf "$tmp"
    }
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM
    cat > "$tmp/payload"
    [ "$(wc -c < "$tmp/payload")" -eq "$((new_length + old_length))" ] || fail 75 "Incomplete transfer."
    if [ "$old_length" -gt 0 ]; then tail -c "$old_length" "$tmp/payload" > "$tmp/original"; else : > "$tmp/original"; fi
    if [ "$new_length" -gt 0 ]; then
        dd if="$tmp/payload" of="$tmp/edited" bs="$new_length" count=1 2>/dev/null
    else
        : > "$tmp/edited"
    fi
    mkdir "$lock" || fail 73 "Another save is in progress."
    locked=1
    regular || fail 72 "The remote path changed or is no longer writable."
    if cmp -s "$file" "$tmp/edited"; then exit 0; fi
    cp -p "$file" "$tmp/replacement"
    cat "$tmp/edited" > "$tmp/replacement"
    cmp -s "$file" "$tmp/original" || fail 74 "The remote file changed. Your edits are still open."
    mv -f "$tmp/replacement" "$file"
    """#
}

enum RemoteTextSaveError: LocalizedError {
    case changed, busy, notWritable

    var errorDescription: String? {
        switch self {
        case .changed: return String(localized: "filePreview.remoteSave.changed", defaultValue: "The remote file changed. Your edits are still open.")
        case .busy: return String(localized: "filePreview.remoteSave.busy", defaultValue: "Another save is in progress. Try saving again.")
        case .notWritable: return String(localized: "filePreview.remoteSave.notWritable", defaultValue: "The remote path must be an existing writable regular file.")
        }
    }
}

extension ProcessSSHFileExplorerTransport {
    nonisolated static func writeRemoteText(connection: SSHFileExplorerConnection, command: String, input: FileHandle) async throws {
        guard !ManagedFileTransferPolicy.isDisabled else { throw ManagedFileTransferPolicy.refusalError() }
        let result = try await runSSHProcess(connection: connection, command: command, input: input)
        switch result.terminationStatus {
        case 0: return
        case 72: throw RemoteTextSaveError.notWritable
        case 73: throw RemoteTextSaveError.busy
        case 74: throw RemoteTextSaveError.changed
        default: throw FileExplorerError.sshCommandFailed(result.stderr)
        }
    }
}
