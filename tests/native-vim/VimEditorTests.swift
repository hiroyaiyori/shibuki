import AppKit

@MainActor
private final class TestTextView: NSTextView {
    let undo = UndoManager()
    override var undoManager: UndoManager? { undo }
}

// Exercise first-responder drawing without bringing a test window to the front.
private final class CursorTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor
private final class TestDocument: VimFileDocument {
    var textContent = ""
    var isDirty = false
    var isSaving = false
    var saves = 0
    var closes = 0
    private var submitted = ""
    private var pending: (@MainActor (Bool) -> Void)?

    func saveTextContent(completion: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never>? {
        saves += 1
        if isDirty {
            submitted = textContent
            isSaving = true
            pending = completion
        } else { completion(true) }
        return nil
    }

    func finish(_ saved: Bool) {
        isSaving = false
        if saved { isDirty = textContent != submitted }
        let completion = pending
        pending = nil
        completion?(saved)
    }

    func closeVimTab() -> Bool {
        closes += 1
        return true
    }
}

@main
struct VimEditorTests {
    @MainActor static func main() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: 160))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = TestTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 160), textContainer: container)
        view.isRichText = false
        view.allowsUndo = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rcURL = directory.appendingPathComponent("vimrc")
        let rc = FileEditorVimRCStore(url: rcURL)
        let vim = FileEditorVim(configuration: rc)
        let document = TestDocument()
        func check(_ result: Bool, _ name: String) {
            guard result else {
                print("FAIL", name, view.string.debugDescription, view.selectedRange(), vim.indicator)
                exit(1)
            }
        }
        func fixture(_ contents: String, _ position: Int = 0) {
            vim.reset()
            view.isEditable = true
            view.string = contents
            view.setSelectedRange(NSRange(location: position, length: 0))
            view.undo.removeAllActions()
        }
        func event(_ key: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags = []) -> Bool {
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                        isARepeat: false, keyCode: code)!
            return vim.handle(e, in: view) { vim.execute($0, on: document, editable: view.isEditable) }
        }
        func keys(_ input: String) {
            for key in input { check(event(String(key)), "consume \(key)") }
        }
        func escape() { check(event("\u{1b}", code: 53), "escape") }

        if CommandLine.arguments.count == 2 {
            struct Comparison: Decodable {
                let source: String, keys: String, expected: String
                let offset: Int, caret: Int
            }
            let data = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            let cases = try! JSONDecoder().decode([Comparison].self, from: data)
            var failures = 0
            for sample in cases {
                fixture(sample.source, sample.offset)
                for key in sample.keys {
                    if key == "\u{1b}" { escape() }
                    else if !event(String(key)) { view.insertText(String(key), replacementRange: view.selectedRange()) }
                }
                if sample.expected != view.string || sample.caret != view.selectedRange().location {
                    print("MISMATCH", sample.keys.debugDescription, sample.source.debugDescription,
                          "expected", sample.expected.debugDescription, sample.caret,
                          "actual", view.string.debugDescription, view.selectedRange().location)
                    failures += 1
                }
            }
            if failures != 0 { exit(1) }
            print("PASS", cases.count, "reference Vim editing sequences")
            return
        }

        fixture("abc", 1)
        keys("ijj")
        check(vim.mode == .normal && view.string == "abc", "default jj exits insert without adding text, even with no vimrc")
        try! NmuxVimRCFile.createIfNeeded(at: rcURL)
        let settings = #"""
        let mapleader = " "
        nnoremap <Leader>w :w<CR>
        nnoremap Q i置換<Esc>
        nnoremap X Q
        nnoremap <C-j> 2j
        inoremap jk <Esc>
        inoremap jj jj
        vnoremap H y
        set ic smartcase nowrapscan timeoutlen=500
        """#
        try! settings.write(to: rcURL, atomically: true, encoding: .utf8)
        try! NmuxVimRCFile.createIfNeeded(at: rcURL)
        check((try! String(contentsOf: rcURL, encoding: .utf8)) == settings, "edit vimrc never overwrites an existing file")
        rc.reload(force: true)
        check(rc.error == nil, "valid vimrc")
        fixture("one\ntwo\nthree")
        keys(" w")
        check(document.saves == 1, "leader mapping invokes host save")
        check(event("j", flags: .control) && view.selectedRange().location == 8, "control mapping")
        keys("Q")
        check(view.string == "one\ntwo\n置換three" && vim.mode == .normal, "mapped insert commits Unicode")
        keys("X")
        check(view.string == "one\ntwo\n置換three", "noremap RHS bypasses other user mappings")
        keys("ijk")
        check(vim.mode == .normal && !view.string.contains("jk"), "insert jk escape")
        fixture("")
        keys("ijj")
        check(vim.mode == .insert && view.string == "jj", "vimrc can override the default jj mapping")
        escape()
        fixture("abc")
        keys("vHlp")
        check(view.string == "abac", "visual-only alias")
        fixture("Abc abc ABC", 9)
        keys("/")
        vim.query = "Abc"
        vim.finishSearch()
        check(view.selectedRange().location == 9 && vim.message != nil, "nowrapscan and smartcase")
        fixture("abc ABC", 0)
        keys("/")
        vim.query = "abc"
        vim.finishSearch()
        check(view.selectedRange().location == 4, "ignorecase in real search")
        try! "set noic\r\ninvalid-setting".write(to: rcURL, atomically: true, encoding: .utf8)
        rc.reload(force: true)
        check(rc.error?.contains("(2)") == true && rc.config.ignoreCase, "invalid vimrc keeps previous settings with correct line number")
        try! "nnoremap Q l\n".write(to: rcURL, atomically: true, encoding: .utf8)
        keys(":source $MYVIMRC")
        check(event("\r", code: 36) && rc.error == nil, "manual reload after an atomic save")
        fixture("abc")
        keys("Q")
        check(view.selectedRange().location == 1 && view.string == "abc", "reload replaced the previous mappings")
        keys("ijj")
        check(vim.mode == .normal && view.string == "abc", "reload restores default jj alongside unrelated user mappings")
        try! "inoremap jk <Esc>\nnnoremap g iA<Esc>\nnnoremap gg iB<Esc>\nset timeoutlen=40\n"
            .write(to: rcURL, atomically: true, encoding: .utf8)
        rc.reload(force: true)
        fixture("..")
        keys("ij")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        check(view.string == "j.." && vim.mode == .insert, "insert prefix passes through on timeout")
        keys("j")
        _ = event("x")
        check(view.string == "jjx..", "unmatched insert chord keeps both keys in order")
        keys("j")
        vim.finishPendingInput(in: view)
        check(view.string == "jjxj..", "flush insert text before blur")
        escape()
        fixture("..")
        keys("gg")
        check(view.string == "B..", "longest complete mapping wins")
        keys("g")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        check(view.string == "AB..", "ambiguous exact match runs on timeout")
        try! FileManager.default.removeItem(at: rcURL)
        rc.reload(force: true)
        check(rc.config.mappings[.normal]?.children.isEmpty == true && !rc.config.ignoreCase, "missing vimrc restores defaults")
        document.saves = 0
        print("PASS vimrc maps, options, reload, error recovery and first-run creation")
        fixture("one two three")
        keys("wdw")
        check(view.string == "one three", "word motion and delete")
        keys("cw")
        check(vim.mode == .insert && view.string == "one ", "change word")
        check(!event("日"), "insert forwards IME input")
        view.insertText("日本語", replacementRange: view.selectedRange())
        escape()
        check(view.selectedRange().location == 6 && vim.mode == .normal, "escape after typing")
        keys(":w")
        check(event("\r", code: 36) && document.saves == 1 && vim.mode == .normal, "write")
        check(!event("s", flags: .command), "command shortcut passes through")

        fixture("a👨‍👩‍👧‍👦e\u{301}日本語\r\ns\r\nagain")
        keys("lx")
        check(view.string == "ae\u{301}日本語\r\ns\r\nagain", "whole emoji delete")
        keys("vl")
        check((view.string as NSString).substring(with: view.selectedRange()) == "e\u{301}日", "whole grapheme visual selection")
        keys("d")
        check(view.string == "a本語\r\ns\r\nagain", "visual delete")
        keys("Gyyggp")
        check(view.string == "a本語\r\nagain\r\ns\r\nagain", "line yank and CRLF paste")
        keys("gg2dd")
        check(view.string == "s\r\nagain", "counted line delete")
        keys("Gdd")
        check(view.string == "s", "delete unterminated last line")
        keys("p")
        check(view.string == "s\nagain", "paste below unterminated line")

        fixture("a\n\nb")
        keys("jyyGp")
        check(view.string == "a\n\nb\n", "paste yanked empty line")

        fixture("abcd\nx\n123456", 3)
        keys("jj")
        check(view.selectedRange().location == 10, "vertical motion preserves column")
        keys("ggVjd")
        check(view.string == "123456", "linewise visual edit")
        keys("o")
        check(view.string == "123456\n" && vim.mode == .insert, "open new line")
        escape()
        fixture("readonly")
        view.isEditable = false
        keys("ddxi:w")
        check(event("\r", code: 36) && document.saves == 1 && view.string == "readonly" && vim.mode == .normal, "read-only guard")
        fixture("one two\r\n  three", 4)
        keys("dw")
        check(view.string == "one \r\n  three", "delete last word keeps line break")
        keys("u")
        check(view.string == "one two\r\n  three", "undo")
        check(event("r", flags: .control) && view.string == "one \r\n  three", "redo")
        func ex(_ command: String) {
            keys(":" + command)
            check(event("\r", code: 36), command)
        }
        fixture("first here\nlast here", 0)
        keys("/")
        vim.query = "here"
        vim.finishSearch()
        check(view.selectedRange().location == 6, "forward search")
        keys("nnN")
        check(view.selectedRange().location == 16, "wrap and reverse repeat")
        keys("?")
        vim.query = "first"
        vim.finishSearch()
        check(view.selectedRange().location == 0, "backward search")
        keys("/")
        vim.query = "no such word"
        vim.finishSearch(cancel: true)
        check(vim.mode == .normal && view.selectedRange().location == 0, "cancel search")
        fixture("one 日本語 two", 5)
        keys("ciw")
        check(view.string == "one  two" && vim.mode == .insert, "change inner Unicode word")
        escape()
        fixture("one two three", 5)
        keys("daw")
        check(view.string == "one three", "delete a word and its space")
        keys("C")
        check(view.string == "one " && vim.mode == .insert, "change to end")
        escape()
        fixture("0123\n4567", 2)
        keys("2D")
        check(view.string == "01", "counted delete to end")

        fixture("a日\n\t\n")
        view.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        layout.ensureLayout(for: container)
        let ascii = vim.blockCursorRect(in: view) ?? .zero
        keys("l")
        let wide = vim.blockCursorRect(in: view) ?? .zero
        check(ascii.width > 4 && wide.minX > ascii.minX && wide.width > ascii.width, "one block per normal-mode glyph")
        keys("j")
        let tab = vim.blockCursorRect(in: view) ?? .zero
        check(tab.minY > ascii.minY && abs(tab.width - ascii.width) < 2, "tabs take one cursor cell")
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        let eof = vim.blockCursorRect(in: view) ?? .zero
        check(eof.minY > tab.minY && eof.width > 4, "block on empty final line")
        keys("i")
        check(vim.blockCursorRect(in: view) == nil, "insert does not draw a block")
        escape()
        fixture("")
        check((vim.blockCursorRect(in: view)?.width ?? 0) > 4, "empty file block")

        fixture("draft")
        document.textContent = "draft"
        document.isDirty = true
        ex("q")
        check(document.closes == 0 && vim.message != nil, "dirty quit keeps draft")
        ex("q!")
        check(document.closes == 1 && document.saves == 1, "forced quit without write")
        document.isDirty = false
        ex("q")
        check(document.closes == 2, "clean quit")
        document.isDirty = true
        ex("wq")
        check(document.isSaving && document.closes == 2, "wait for write")
        ex("q!")
        check(document.closes == 2, "pending write cannot race discard")
        document.finish(false)
        check(vim.message != nil && document.closes == 2 && document.isDirty, "failed write preserves draft")
        check(event("Z", code: 6, flags: .shift), "physical Shift-Z")
        escape()
        keys("Z")
        check(!document.isSaving, "escape cancels the first Z")
        check(event("Z", code: 6, flags: .shift), "second Shift-Z")
        document.textContent = "newer draft"
        document.finish(true)
        check(document.closes == 2, "retain edits while writing")
        ex("x")
        document.finish(true)
        check(document.closes == 3, "successful write closes document")
        keys("ZQ")
        check(document.closes == 4, "normal-mode forced quit")
        let writes = document.saves
        view.isEditable = false
        check(event("Z", code: 6, flags: .shift) && event("Z", code: 6, flags: .shift), "Shift-Z twice")
        check(document.closes == 5 && document.saves == writes, "clean ZZ closes even a read-only file without writing")
        ex("nonsense")
        check(vim.indicator.hasPrefix("E492") && document.closes == 5, "unknown command")
        print("PASS Vim block geometry, search and text objects, write/quit/discard, save errors and concurrent edits")
        fixture("あいう")
        keys("i")
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check(view.hasMarkedText() && !event("\u{1b}", code: 53) && vim.mode == .insert, "IME handles composition escape")
        view.insertText("日本", replacementRange: view.markedRange())
        escape()
        keys("A")
        view.insertText("一", replacementRange: view.selectedRange())
        view.insertText("二", replacementRange: view.selectedRange())
        view.deleteBackward(nil)
        view.insertText("語", replacementRange: view.selectedRange())
        escape()
        keys("0.")
        check(view.string == "日本あいう一語一語", "repeat committed insertion after backspace")
        fixture("old token")
        keys("ciw")
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertText("仮名", replacementRange: view.markedRange())
        escape()
        keys("w.")
        check(view.string == "仮名 仮名", "dot replays committed IME text")
        fixture("read only")
        view.isEditable = false
        keys("rX.diW")
        check(view.string == "read only", "replacement and repeat respect read-only")
        print("PASS Vim events, edit ranges, CRLF, emoji, Japanese IME, read-only and save routing")

        _ = NSApplication.shared
        let window = CursorTestWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        check(window.makeFirstResponder(view), "focus the newly opened editor")
        func cursorPixels() -> CGRect {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 160,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 1600, bitsPerPixel: 32)!
            let bytes = bitmap.bitmapData!
            memset(bytes, 0, bitmap.bytesPerRow * bitmap.pixelsHigh)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            vim.drawCursor(in: view, dirtyRect: view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            var bounds = CGRect.null
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where bytes[y * bitmap.bytesPerRow + x * 4 + 3] > 32 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            return bounds
        }

        for contents in ["Hello", ""] {
            fixture(contents)
            let block = cursorPixels()
            keys("i")
            let bar = cursorPixels()
            check((2...3).contains(bar.width) && bar.height > 5 && block.width > bar.width,
                  "first i paints a visible bar, including in an empty editor")
            view.insertText("日", replacementRange: view.selectedRange())
            check(cursorPixels().minX > bar.minX, "bar follows native text insertion")
            escape()
            check(cursorPixels().width > bar.width, "escape paints the block again")
        }
        keys("i")
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        check(!vim.drawsCursor(in: view) && cursorPixels().isNull, "IME owns the composition caret")
        view.insertText("仮名", replacementRange: view.markedRange())
        check(!cursorPixels().isNull, "insert bar returns after committing composition")
        window.makeFirstResponder(nil)
        check(cursorPixels().isNull, "unfocused editor has no Vim caret")
        print("PASS rendered Vim insertion caret on first i, typing, Escape, IME and blur")
    }
}
