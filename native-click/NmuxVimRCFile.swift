
import AppKit

enum NmuxVimRCFile {
    static var url: URL {
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        let root = xdg.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        let preferred = root.appendingPathComponent("shibuki/vimrc")
        let legacy = root.appendingPathComponent("nmux/vimrc")
        let files = FileManager.default
        return files.fileExists(atPath: legacy.path) && !files.fileExists(atPath: preferred.path) ? legacy : preferred
    }

    static let example = #"""
    " shibuki file editor — uncomment the settings you want.
    " In Insert mode, jj defaults to <Esc>. Uncomment the next line for literal jj.
    " inoremap jj jj
    " let mapleader = " "
    " nnoremap <Leader>w :w<CR>
    " inoremap jk <Esc>
    " set ignorecase smartcase
    " set timeoutlen=500

    """#

    static func createIfNeeded(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try Data(example.utf8).write(to: url, options: .withoutOverwriting) }
        catch let error as CocoaError where error.code == .fileWriteFileExists { }
    }

    @MainActor static func open() {
        do { try createIfNeeded(at: url) } catch { NSApp.presentError(error); return }
        if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init()) { _, error in
                if let error { Task { @MainActor in NSApp.presentError(error) } }
            }
        } else if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
