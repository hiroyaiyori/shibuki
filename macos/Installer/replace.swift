import AppKit
import Darwin
import Foundation

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func rename(_ from: URL, to: URL, swap: Bool = false) throws {
    guard renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

@MainActor
func update(legacy: URL, target: URL, staged: URL) async throws {
    let fm = FileManager.default
    let stage = staged.deletingLastPathComponent()
    let backup = stage.appendingPathComponent("previous-nmux.app")
    let marker = stage.appendingPathComponent("keep-backup")
    func path(_ u: URL) -> String { u.resolvingSymlinksInPath().standardizedFileURL.path }
    let installPaths = Set([path(legacy), path(target)])
    func instances() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            !app.isTerminated && app.bundleURL.map { installPaths.contains(path($0)) } == true
        }
    }
    func launch(_ url: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let launched: String? = try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: app?.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path) }
            }
        }
        guard launched == path(url) else {
            throw UpdateError("指定したアプリを再起動できませんでした。")
        }
    }

    let running = instances()
    let original = running.first?.bundleURL
    for app in running where !app.isTerminated {
        guard app.terminate() || app.isTerminated else { throw UpdateError("アプリを通常終了できませんでした。") }
    }
    for _ in 0..<180 {
        if instances().isEmpty { break }
        try await Task.sleep(nanoseconds: 500_000_000)
    }
    guard instances().isEmpty else { throw UpdateError("終了を待機しました。アプリを閉じてから再実行してください。") }
    try Data().write(to: marker)
    let replaceExisting = fm.fileExists(atPath: target.path)
    var movedLegacy = false
    var published = false
    do {
        if fm.fileExists(atPath: legacy.path) {
            try rename(legacy, to: backup)
            movedLegacy = true
        }
        try rename(staged, to: target, swap: replaceExisting)
        published = true
        if original != nil { try await launch(target) }
    } catch {
        if published { try rename(target, to: staged, swap: replaceExisting) }
        if movedLegacy { try rename(backup, to: legacy) }
        try fm.removeItem(at: marker)
        if let original { try? await launch(original) }
        throw error
    }
    try fm.removeItem(at: marker)
}

do {
    let args = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
    guard args.count == 3 else { throw UpdateError("更新対象のパスを指定してください。") }
    try await update(legacy: args[0], target: args[1], staged: args[2])
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
