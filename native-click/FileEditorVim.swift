
import AppKit
import SwiftUI

private struct FileEditorVimEnvironmentKey: EnvironmentKey {
    static let defaultValue: FileEditorVim? = nil
}

extension EnvironmentValues {
    var fileEditorVim: FileEditorVim? {
        get { self[FileEditorVimEnvironmentKey.self] }
        set { self[FileEditorVimEnvironmentKey.self] = newValue }
    }
}

/// Each source editor owns its cursor state. Only the preference and the unnamed register are shared.
struct FileEditorVimStatus: ViewModifier {
    @AppStorage("fileEditor.vimMode") private var enabled = false
    @StateObject private var vim = FileEditorVim()

    @FocusState private var searchFocused: Bool

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content.environment(\.fileEditorVim, enabled ? vim : nil)
            if enabled {
                Divider()
                HStack(spacing: 2) {
                    Text(verbatim: vim.indicator)
                    if vim.isSearching {
                        TextField("", text: $vim.query)
                            .textFieldStyle(.plain).focused($searchFocused)
                            .onAppear { searchFocused = true }
                            .onSubmit { vim.finishSearch() }
                            .onExitCommand { vim.finishSearch(cancel: true) }
                            .accessibilityLabel(String(localized: "fileEditor.vim.search", defaultValue: "Find in file"))
                    }
                }
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 2)
                    .accessibilityIdentifier("FileEditorVimMode")
            }
        }
        .onChange(of: enabled) { vim.preferenceChanged() }
    }
}

@MainActor
protocol VimFileDocument: AnyObject {
    var textContent: String { get }
    var isDirty: Bool { get }
    var isSaving: Bool { get }
    @discardableResult
    func saveTextContent(completion: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never>?
    func closeVimTab() -> Bool
}

@MainActor
final class FileEditorVim: ObservableObject {
    enum ExCommand {
        case write, quit, discard, writeQuit, exitIfChanged
        init?(_ command: String) {
            switch command.trimmingCharacters(in: .whitespaces) {
            case "w", "write": self = .write
            case "q", "quit": self = .quit
            case "q!", "quit!": self = .discard
            case "wq": self = .writeQuit
            case "x", "xit", "exit": self = .exitIfChanged
            default: return nil
            }
        }
    }

    enum Mode: String {
        case normal = "NORMAL", insert = "INSERT", visual = "VISUAL", visualLine = "VISUAL LINE", command = ":", forwardSearch = "/", backwardSearch = "?"
    }

    @Published private(set) var mode: Mode = .normal
    @Published private var command = ""
    @Published private(set) var message: String?
    @Published var query = ""
    var indicator: String { message ?? (mode == .command ? ":" + command : (mode == .normal ? rc.error : nil) ?? mode.rawValue) }
    var isSearching: Bool { mode == .forwardSearch || mode == .backwardSearch }
    var usesBlockCursor: Bool { mode == .normal || mode == .command }
    func drawsCursor(in view: NSTextView) -> Bool {
        (usesBlockCursor || mode == .insert) && !view.hasMarkedText()
            && view.selectedRanges.count == 1 && view.selectedRange().length == 0
    }

    func drawCursor(in view: NSTextView, dirtyRect: NSRect) {
        guard let window = view.window, window.isKeyWindow, window.firstResponder === view,
              drawsCursor(in: view) else { return }
        let caret: NSRect
        let color: NSColor
        if mode == .insert {
            // TextKit supplies the actual insertion position, including soft wraps and EOF.
            let screenRect = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
            guard screenRect.height > 0 else { return }
            var bar = view.convert(window.convertFromScreen(screenRect), from: nil)
            bar.size.width = 2
            caret = bar
            color = view.insertionPointColor
        } else {
            guard let block = blockCursorRect(in: view) else { return }
            caret = block
            color = view.insertionPointColor.withAlphaComponent(0.52)
        }
        if caret.intersects(dirtyRect) {
            color.setFill()
            caret.fill()
        }
    }

    func blockCursorRect(in view: NSTextView) -> NSRect? {
        guard usesBlockCursor, !view.hasMarkedText(), view.selectedRange().length == 0,
              let text = view.textStorage?.mutableString, let layout = view.layoutManager,
              let container = view.textContainer else { return nil }
        let font = view.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let cell = max(1, (" " as NSString).size(withAttributes: [.font: font]).width)
        let position = VimTextBuffer(text: text).normalPosition(view.selectedRange().location)
        let origin = view.textContainerOrigin
        if position == text.length {
            let fragment = layout.extraLineFragmentRect
            return NSRect(x: origin.x + container.lineFragmentPadding + fragment.minX,
                          y: origin.y + fragment.minY, width: cell,
                          height: fragment.height > 0 ? fragment.height : layout.defaultLineHeight(for: font))
        }

        let characters = text.rangeOfComposedCharacterSequence(at: position)
        let glyphs = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let fragment = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil,
                                               withoutAdditionalLayout: true)
        guard fragment.height > 0 else { return nil }
        let symbol = text.character(at: position)
        let isControl = symbol == 9 || symbol == 10 || symbol == 13 || symbol == 0x2028 || symbol == 0x2029
        let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let x = isControl ? fragment.minX + layout.location(forGlyphAt: glyphs.location).x : bounds.minX
        return NSRect(x: origin.x + x, y: origin.y + fragment.minY,
                      width: isControl ? cell : max(cell, bounds.width), height: fragment.height)
    }

    private weak var searchView: NSTextView?
    private var lastSearch: (query: String, backwards: Bool)?
    private var aroundObject: Bool?
    private var pendingZ = false

    func execute(_ action: ExCommand, on document: any VimFileDocument, editable: Bool) {
        if document.isSaving {
            message = String(localized: "fileEditor.vim.saving", defaultValue: "A save is in progress.")
            return
        }
        switch action {
        case .exitIfChanged where !document.isDirty:
            if !document.closeVimTab() { showCloseFailure() }
        case .write, .writeQuit, .exitIfChanged:
            guard editable else {
                message = String(localized: "fileEditor.vim.readOnly", defaultValue: "This file is read-only.")
                return
            }
            let submitted = document.textContent
            document.saveTextContent { [weak self, weak document] saved in
                guard let document else { return }
                guard saved else {
                    self?.message = String(localized: "fileEditor.vim.saveFailed", defaultValue: "Could not save the file.")
                    return
                }
                guard action != .write else { return }
                guard !document.isDirty, !document.isSaving, document.textContent == submitted else {
                    self?.showUnsavedChanges()
                    return
                }
                if !document.closeVimTab() { self?.showCloseFailure() }
            }
        case .quit, .discard:
            if action == .quit && document.isDirty { showUnsavedChanges(); return }
            if !document.closeVimTab() { showCloseFailure() }
        }
    }

    private func showCloseFailure() {
        message = String(localized: "fileEditor.vim.closeFailed", defaultValue: "Could not close this tab.")
    }

    private func showUnsavedChanges() {
        message = String(localized: "fileEditor.vim.unsaved", defaultValue: "Unsaved changes. Use :wq to save or :q! to discard.")
    }

    private struct Change {
        let keys: [Character]
        var insertion: String?
    }

    // AppKit owns insert mode, including paste and IME composition. Observe only
    // the inserted span so a dot command replays the final, committed characters.
    @MainActor
    private final class InsertSession: NSObject {
        let change: Change
        let changedBeforeTyping: Bool
        let copies: Int
        let separator: String
        weak var storage: NSTextStorage?
        var span: NSRange?

        init(change: Change, changed: Bool, copies: Int, separator: String, view: NSTextView) {
            self.change = change
            changedBeforeTyping = changed
            self.copies = copies
            self.separator = separator
            storage = view.textStorage
            span = view.selectedRange()
            super.init()
            if let storage {
                NotificationCenter.default.addObserver(self, selector: #selector(edited(_:)),
                    name: NSTextStorage.willProcessEditingNotification, object: storage)
            }
        }

        @objc private func edited(_ notification: Notification) {
            guard let span, let storage, storage.editedMask.contains(.editedCharacters) else { return }
            // Read before TextKit widens the invalidated range to repair font attributes.
            let edit = storage.editedRange
            let previousLength = edit.length - storage.changeInLength
            guard edit.location >= span.location, previousLength >= 0,
                  edit.location + previousLength <= NSMaxRange(span) else {
                self.span = nil
                return
            }
            self.span = NSRange(location: span.location, length: span.length + storage.changeInLength)
        }
    }

    private var lastChange: Change?
    private var insertSession: InsertSession?
    private var commandKeys: [Character] = []
    private var replaying = false

    private func replacingCount(in keys: [Character], with count: Int) -> [Character] {
        let digits = { (c: Character) in c.isASCII && c.isNumber }
        var rest = keys[...]
        var result: [Character] = []
        // Counts may precede the register, the operator or the motion.
        rest = rest.drop(while: digits)
        if rest.first == "\"", rest.count >= 2 {
            result.append(contentsOf: rest.prefix(2))
            rest = rest.dropFirst(2).drop(while: digits)
        }
        result.append(contentsOf: String(count))
        if let op = rest.first, "dcy".contains(op) {
            result.append(op)
            rest = rest.dropFirst().drop(while: digits)
        }
        return result + rest
    }

    private func beginInsert(_ keys: [Character], changed: Bool, copies: Int = 1, separator: String = "", in view: NSTextView) {
        mode = .insert
        insertSession = InsertSession(change: Change(keys: keys), changed: changed, copies: copies, separator: separator, view: view)
    }

    private func finishInsert(in view: NSTextView) {
        guard let session = insertSession else { return }
        insertSession = nil
        guard let span = session.span, let storage = session.storage, storage === view.textStorage,
              NSMaxRange(span) <= storage.length else {
            if !replaying { lastChange = nil }
            return
        }
        let inserted = storage.mutableString.substring(with: span)
        let unit = session.separator + inserted
        if session.copies > 1 && !unit.isEmpty && canRepeat(unit, count: session.copies - 1) {
            view.insertText(String(repeating: unit, count: session.copies - 1),
                            replacementRange: NSRange(location: NSMaxRange(span), length: 0))
        }
        guard !replaying, session.changedBeforeTyping || !inserted.isEmpty else { return }
        if session.change.keys.isEmpty { lastChange = nil; return }
        lastChange = Change(keys: session.change.keys, insertion: inserted)
    }

    // Match the editor's 16 MiB load budget when a count expands a single edit.
    private func canRepeat(_ text: String, count: Int) -> Bool {
        text.utf8.count <= (16 * 1024 * 1024) / max(1, count)
    }

    private func recordChange(_ keys: [Character]) {
        if !replaying { lastChange = keys.isEmpty ? nil : Change(keys: keys) }
    }

    private func repeatChange(count override: Int, in view: NSTextView, buffer: VimTextBuffer) {
        guard view.isEditable, let lastChange, !replaying else { return }
        var keys = lastChange.keys
        if override > 0 {
            keys = replacingCount(in: keys, with: override)
            self.lastChange = Change(keys: keys, insertion: lastChange.insertion)
        }
        replaying = true
        view.breakUndoCoalescing()
        let undo = view.undoManager
        undo?.beginUndoGrouping()
        defer {
            undo?.endUndoGrouping()
            view.breakUndoCoalescing()
            replaying = false
        }
        // Only edit commands are recorded. Host commands like :wq never participate.
        for key in keys { normalKey(key, in: view, buffer: buffer, perform: { _ in }) }
        if mode == .insert {
            if let insertion = lastChange.insertion, !insertion.isEmpty {
                view.insertText(insertion, replacementRange: view.selectedRange())
            }
            leaveInsert(in: view, buffer: buffer)
        }
    }

    private func leaveInsert(in view: NSTextView, buffer: VimTextBuffer) {
        finishInsert(in: view)
        let head = view.selectedRange().location
        let position = head > buffer.line(at: head).start ? buffer.previous(head) : head
        view.breakUndoCoalescing()
        reset()
        place(buffer.normalPosition(position), in: view)
    }

    private struct CharacterFind {
        let key: Character
        let needle: Character
        var forward: Bool { key == "f" || key == "t" }
        var till: Bool { key == "t" || key == "T" }
    }
    private var argumentFor: Character?
    private var lastCharacterFind: CharacterFind?

    private struct Register {
        let text: String
        let linewise: Bool
    }
    private static var unnamed: Register?
    private static var named: [Character: Register] = [:]
    private var registerName: Character?
    private var awaitingRegister = false
    private let clipboard: NSPasteboard?

    init(clipboard: NSPasteboard? = nil, configuration: FileEditorVimRCStore? = nil) {
        self.clipboard = clipboard
        rc = configuration ?? .shared
    }

    private func store(_ value: Register, in name: Character?) {
        guard name != "_" else { return }
        var stored = value
        if let name, name.isLetter {
            let lower = Character(name.lowercased())
            if name.isUppercase, let old = Self.named[lower] {
                stored = Register(text: old.text + (old.linewise ? "\n" : "") + value.text,
                                  linewise: old.linewise || value.linewise)
            }
            Self.named[lower] = stored
        } else if name == "+" || name == "*" {
            let board = clipboard ?? .general
            board.clearContents()
            board.setString(value.text + (value.linewise ? "\n" : ""), forType: .string)
        }
        Self.unnamed = stored
    }

    private func readRegister() -> Register? {
        guard let name = registerName, name != "\"" else { return Self.unnamed }
        if name == "+" || name == "*" {
            guard var text = (clipboard ?? .general).string(forType: .string), !text.isEmpty else { return nil }
            let linewise = text.last?.isNewline == true
            if linewise { text.removeLast() }
            return Register(text: text, linewise: linewise)
        }
        return Self.named[Character(name.lowercased())]
    }

    private var pendingOperator: Character?
    private var pendingG = false
    private var count = 0
    private var operatorCount = 1
    private var visualAnchor = 0
    private var visualHead = 0
    private var desiredColumn: Int?

    func cancelPending() {
        count = 0
        pendingG = false
        argumentFor = nil
        registerName = nil
        awaitingRegister = false
        commandKeys.removeAll(keepingCapacity: true)
        aroundObject = nil
        pendingZ = false
        pendingOperator = nil
        operatorCount = 1
    }

    func preferenceChanged() {
        if let mappingView { finishPendingInput(in: mappingView) }
        reset()
    }

    func reset() {
        cancelPending()
        mode = .normal
        insertSession = nil
        message = nil
        searchView = nil
        command = ""
        desiredColumn = nil
    }

    private var isVisual: Bool { mode == .visual || mode == .visualLine }

    private let rc: FileEditorVimRCStore
    private var pendingMapping: [(key: String, event: NSEvent)] = []
    private var mappingTimeout: Task<Void, Never>?
    private var mappingGeneration = -1
    private var lastRCError: String?
    private weak var mappingView: NSTextView?

    private var mappingContext: FileEditorVimRC.Context? {
        if mode == .insert { return .insert }
        guard pendingOperator == nil, argumentFor == nil, aroundObject == nil, !pendingZ,
              !pendingG, !awaitingRegister else { return nil }
        if isVisual { return .visual }
        return mode == .normal ? .normal : nil
    }

    private static let specialKeys: [UInt16: String] = [
        53: "<esc>", 36: "<cr>", 76: "<cr>", 51: "<bs>", 48: "<tab>",
        123: "<left>", 124: "<right>", 125: "<down>", 126: "<up>"
    ]

    private func mappingKey(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.option, .control, .command, .shift])
        guard !flags.contains(.command), !flags.contains(.option) else { return nil }
        if flags == .control, let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 {
            return key == "[" ? "<esc>" : "<c-\(key)>"
        }
        if flags.contains(.control) { return nil }
        if let key = Self.specialKeys[event.keyCode] { return flags.isEmpty ? key : nil }
        return event.characters.flatMap { $0.count == 1 ? $0 : nil }
    }

    // On blur or a mouse click, replay deferred insert text in its original view
    // before AppKit moves the caret or the panel saves its buffer.
    func finishPendingInput(in view: NSTextView) {
        let pending = takeMapping()
        if mode == .insert && view.isEditable && !view.hasMarkedText() {
            for item in pending { view.interpretKeyEvents([item.event]) }
        }
    }

    private func takeMapping() -> [(key: String, event: NSEvent)] {
        mappingTimeout?.cancel()
        mappingTimeout = nil
        mappingView = nil
        let events = pendingMapping
        pendingMapping.removeAll(keepingCapacity: true)
        return events
    }

    func handle(_ event: NSEvent, in view: NSTextView, perform: @escaping (ExCommand) -> Void) -> Bool {
        rc.reload()
        if lastRCError != rc.error { lastRCError = rc.error; objectWillChange.send() }
        if let mappingView, mappingView !== view { finishPendingInput(in: mappingView) }
        if mappingGeneration != rc.generation {
            finishPendingInput(in: view)
            mappingGeneration = rc.generation
        }
        guard !view.hasMarkedText(), let key = mappingKey(event),
              let context = mappingContext, let root = rc.config.mappings[context] else {
            finishPendingInput(in: view)
            return handleBuiltin(event, in: view, perform: perform)
        }
        guard !pendingMapping.isEmpty || root.children[key] != nil else {
            return handleBuiltin(event, in: view, perform: perform)
        }
        pendingMapping.append((key, event))
        resolveMapping(in: view, expired: false, perform: perform)
        return true
    }

    private func resolveMapping(in view: NSTextView, expired: Bool, perform: @escaping (ExCommand) -> Void) {
        let pending = takeMapping()
        guard !pending.isEmpty else { return }
        var node = mappingContext.flatMap { rc.config.mappings[$0] }
        var match: (end: Int, rhs: [String])?
        for (index, item) in pending.enumerated() {
            node = node?.children[item.key]
            guard let node else { break }
            if let rhs = node.replacement { match = (index + 1, rhs) }
        }
        if let node, !node.children.isEmpty, !expired, rc.config.timeoutMS > 0 {
            pendingMapping = pending
            mappingView = view
            let delay = UInt64(rc.config.timeoutMS) * 1_000_000
            mappingTimeout = Task { @MainActor [weak self, weak view] in
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                if let self, let view { self.resolveMapping(in: view, expired: true, perform: perform) }
            }
            return
        }
        let consumed: Int
        if let match {
            consumed = match.end
            for key in match.rhs { sendMappedKey(key, in: view, perform: perform) }
        } else {
            consumed = 1
            let event = pending[0].event
            if !handleBuiltin(event, in: view, perform: perform) { view.interpretKeyEvents([event]) }
        }
        for item in pending.dropFirst(consumed) {
            if !handle(item.event, in: view, perform: perform) { view.interpretKeyEvents([item.event]) }
        }
    }

    private func sendMappedKey(_ key: String, in view: NSTextView, perform: (ExCommand) -> Void) {
        let code = Self.specialKeys.first(where: { $0.value == key && $0.key != 76 })?.key ?? 0
        let control = key.hasPrefix("<c-")
        let characters: String
        switch key {
        case "<esc>": characters = "\u{1b}"
        case "<cr>": characters = "\r"
        case "<bs>": characters = "\u{7f}"
        case "<tab>": characters = "\t"
        default: characters = control ? String(key.dropFirst(3).dropLast()) : key
        }
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: control ? [.control] : [],
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        if !handleBuiltin(e, in: view, perform: perform), mode == .insert, view.isEditable {
            switch key {
            case "<bs>": view.deleteBackward(nil)
            case "<cr>": view.insertNewline(nil)
            case "<tab>": view.insertTab(nil)
            case "<left>": view.moveLeft(nil)
            case "<right>": view.moveRight(nil)
            case "<up>": view.moveUp(nil)
            case "<down>": view.moveDown(nil)
            default:
                if control { view.interpretKeyEvents([e]) }
                else { view.insertText(characters, replacementRange: view.selectedRange()) }
            }
        }
    }

    private func handleBuiltin(_ event: NSEvent, in view: NSTextView, perform: (ExCommand) -> Void) -> Bool {
        guard !event.modifierFlags.contains(.command), !view.hasMarkedText(),
              let text = view.textStorage?.mutableString else { return false }
        if message != nil { message = nil }
        let flags = event.modifierFlags.intersection([.option, .control, .shift])
        let key = event.charactersIgnoringModifiers
        let buffer = VimTextBuffer(text: text)
        if event.keyCode == 53 || (flags == .control && key == "[") {
            if mode == .insert { leaveInsert(in: view, buffer: buffer); return true }
            let position = isVisual ? visualHead : view.selectedRange().location
            view.breakUndoCoalescing()
            reset()
            place(buffer.normalPosition(position), in: view)
            return true
        }
        if mode == .insert { return false }
        // The search field becomes first responder on the next SwiftUI update.
        // Capture early keystrokes while the editor still owns focus.
        if isSearching {
            switch event.keyCode {
            case 36, 76: finishSearch()
            case 51: if !query.isEmpty { query.removeLast() }
            default:
                if !flags.contains(.control), let typed = event.characters,
                   !typed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                    query += typed
                }
            }
            return true
        }
        if flags == .control && key == "r" && mode == .normal {
            if view.isEditable { view.undoManager?.redo() }
            cancelPending()
            return true
        }
        // An unbound text-system chord must not insert or delete text in Normal mode.
        guard !flags.contains(.control), !flags.contains(.option) else { cancelPending(); return true }
        if mode == .command {
            switch event.keyCode {
            case 36, 76:
                let entry = command
                reset()
                if ["source $MYVIMRC", "so $MYVIMRC", "source ~/.config/shibuki/vimrc", "source ~/.config/nmux/vimrc", "vimrc-reload"].contains(entry) {
                    rc.reload(force: true)
                    message = rc.error ?? "vimrc ✓"
                } else if entry == "vimrc" { NmuxVimRCFile.open() }
                else if let action = ExCommand(entry) { perform(action) }
                else if !entry.isEmpty { message = "E492: :" + entry }
            case 51:
                if command.isEmpty { reset() } else { command.removeLast() }
            default:
                if let input = event.characters, input.count == 1, command.count < 32 { command += input }
            }
            return true
        }
        let input: Character
        switch event.keyCode {
        case 123: input = "h"
        case 124: input = "l"
        case 125: input = "j"
        case 126: input = "k"
        default:
            guard let characters = event.characters, characters.count == 1, let first = characters.first else {
                cancelPending()
                return true
            }
            input = first
        }
        normalKey(input, in: view, buffer: buffer, perform: perform)
        return true
    }

    private func normalKey(_ input: Character, in view: NSTextView, buffer: VimTextBuffer,
                           perform: (ExCommand) -> Void) {
        commandKeys.append(input)
        if awaitingRegister {
            awaitingRegister = false
            if (input.isASCII && input.isLetter) || "\"+*_".contains(input) { registerName = input }
            else { cancelPending() }
            return
        }
        if input == "\"", argumentFor == nil, aroundObject == nil, pendingOperator == nil, !pendingG, !pendingZ {
            awaitingRegister = true
            return
        }
        if mode == .normal, input == ".", pendingOperator == nil, argumentFor == nil,
           !pendingG, !pendingZ, aroundObject == nil {
            let override = count
            cancelPending()
            repeatChange(count: override, in: view, buffer: buffer)
            return
        }
        if pendingZ {
            cancelPending()
            if input == "Z" { perform(.exitIfChanged) }
            if input == "Q" { perform(.discard) }
            return
        }
        let argument = argumentFor
        argumentFor = nil
        if argument == nil && aroundObject == nil && input.isASCII, let digit = input.wholeNumberValue, count != 0 || digit != 0 {
            count = min(9999, count * 10 + digit)
            return
        }
        let steps = min(9999, max(count, 1) * operatorCount)
        let start = buffer.normalPosition(isVisual ? visualHead : view.selectedRange().location)
        let line = buffer.line(at: start)
        if input != "j" && input != "k" { desiredColumn = nil }
        if let around = aroundObject {
            guard let range = buffer.textObject(input, at: start, around: around, count: steps) else {
                cancelPending()
                return
            }
            let entireLines = range.length > 0 && buffer.line(at: range.location).start == range.location &&
                buffer.line(at: NSMaxRange(range)).start == NSMaxRange(range)
            if let op = pendingOperator {
                apply(op, range: range, linewise: entireLines, keys: commandKeys, in: view, buffer: buffer)
            } else if isVisual && range.length > 0 {
                mode = entireLines ? .visualLine : .visual
                visualAnchor = range.location
                visualHead = buffer.previous(NSMaxRange(range))
                updateVisualSelection(in: view, buffer: buffer)
                cancelPending()
            } else { cancelPending() }
            return
        }
        if argument == nil, pendingOperator != nil || isVisual, input == "i" || input == "a" {
            aroundObject = input == "a"
            return
        }
        if argument == nil && pendingG && input != "g" { cancelPending(); return }
        if argument == nil && input == "g" && !pendingG { pendingG = true; return }

        if argument == nil, let op = pendingOperator, op == input {
            let last = buffer.vertical(from: start, lines: steps - 1, column: 0)
            apply(op, range: buffer.lineSpan(start, last), linewise: true, keys: commandKeys, in: view, buffer: buffer)
            return
        }
        let target: Int
        var inclusive = false
        var linewise = false
        var find: CharacterFind?
        if let argument {
            if argument == "r" {
                replaceCharacters(with: input, at: start, count: steps, keys: commandKeys, in: view, buffer: buffer)
                cancelPending()
                return
            }
            find = CharacterFind(key: argument, needle: input)
            lastCharacterFind = find
        } else if input == ";" || input == "," {
            find = lastCharacterFind
            if find == nil { cancelPending(); return }
        }
        if let find {
            let repeated = argument == nil
            let forward = repeated && input == "," ? !find.forward : find.forward
            guard let position = buffer.characterTarget(find.needle, from: start, forward: forward,
                                                       till: find.till, repeating: repeated, count: steps) else {
                cancelPending()
                return
            }
            finishMotion(from: start, to: position, inclusive: forward, linewise: false, in: view, buffer: buffer)
            return
        }
        switch input {
        case "f", "F", "t", "T":
            argumentFor = input
            return
        case "r" where !isVisual && pendingOperator == nil:
            argumentFor = "r"
            return
        case "%" where count == 0 && operatorCount == 1:
            guard let match = buffer.matchingBracket(from: start) else { cancelPending(); return }
            target = match
            inclusive = true
        case "h", "l":
            let limit = input == "h" ? line.start : (pendingOperator == nil ? buffer.normalPosition(line.contentEnd) : line.contentEnd)
            target = buffer.walk(start, toward: limit, steps: steps)
        case "j", "k":
            let column = desiredColumn ?? buffer.column(at: start)
            desiredColumn = column
            target = buffer.vertical(from: start, lines: input == "j" ? steps : -steps, column: column)
            linewise = true
        case "0": target = line.start
        case "^": target = buffer.firstNonblank(line)
        case "$":
            let last = buffer.vertical(from: start, lines: steps - 1, column: 0)
            target = buffer.normalPosition(buffer.line(at: last).contentEnd)
            inclusive = true
        case "w", "b", "e", "W", "B", "E":
            // Like Vim, cw over a word changes through its end, leaving the separating space.
            let small = Character(input.lowercased())
            let changeWord = small == "w" && pendingOperator == "c" && start < buffer.text.length && buffer.kind(at: start) != .space
            var destination = buffer.word(from: start, motion: changeWord ? "e" : small, steps: steps, changeWord: changeWord, big: input.isUppercase)
            // An exclusive operator ending on the next line's first word stops before the line break.
            if small == "w", pendingOperator != nil, !changeWord, destination > line.contentEnd {
                let destinationLine = buffer.line(at: destination)
                if destination == buffer.firstNonblank(destinationLine), destinationLine.start > 0 {
                    destination = buffer.line(at: destinationLine.start - 1).contentEnd
                }
            }
            target = destination
            inclusive = small == "e" || changeWord
        case "g", "G":
            target = buffer.firstNonblank(buffer.line(at: input == "G" && count == 0 && operatorCount == 1
                ? buffer.lastLineStart : buffer.vertical(from: 0, lines: steps - 1, column: 0)))
            linewise = true
        default:
            if pendingOperator != nil { cancelPending(); return }
            action(input, at: start, steps: steps, keys: isVisual ? [] : commandKeys, in: view, buffer: buffer)
            return
        }
        finishMotion(from: start, to: target, inclusive: inclusive, linewise: linewise, in: view, buffer: buffer)
    }

    private func finishMotion(from start: Int, to target: Int, inclusive: Bool, linewise: Bool,
                              in view: NSTextView, buffer: VimTextBuffer) {
        if let op = pendingOperator {
            let upper = max(start, target)
            let end = inclusive && upper < buffer.line(at: upper).contentEnd ? buffer.next(upper) : upper
            let range = linewise ? buffer.lineSpan(start, target) : NSRange(location: min(start, target), length: end - min(start, target))
            apply(op, range: range, linewise: linewise, keys: commandKeys, in: view, buffer: buffer)
        } else {
            cancelPending()
            let position = buffer.normalPosition(target)
            if isVisual {
                visualHead = position
                updateVisualSelection(in: view, buffer: buffer)
            } else { place(position, in: view) }
        }
    }

    private func action(_ key: Character, at start: Int, steps: Int, keys: [Character], in view: NSTextView, buffer: VimTextBuffer) {
        let line = buffer.line(at: start)
        switch key {
        case "v", "V":
            let next: Mode = key == "v" ? .visual : .visualLine
            if mode == next {
                reset()
                place(start, in: view)
            } else {
                if !isVisual { visualAnchor = start; visualHead = start }
                mode = next
                updateVisualSelection(in: view, buffer: buffer)
            }
        case "d", "c", "y":
            if isVisual {
                apply(key, range: view.selectedRange(), linewise: mode == .visualLine, keys: keys, in: view, buffer: buffer)
            } else {
                pendingOperator = key
                operatorCount = steps
                count = 0
                return
            }
        case "Z":
            if !isVisual { pendingZ = true; return }
        case "/", "?":
            if !isVisual {
                query = ""
                searchView = view
                mode = key == "/" ? .forwardSearch : .backwardSearch
            }
        case "n", "N":
            if !isVisual, let lastSearch {
                find(lastSearch.query, backwards: key == "n" ? lastSearch.backwards : !lastSearch.backwards, in: view, count: steps)
            }
        case "D", "C":
            if !isVisual {
                let endLine = buffer.vertical(from: start, lines: steps - 1, column: 0)
                let range = NSRange(location: start, length: buffer.line(at: endLine).contentEnd - start)
                apply(key == "D" ? "d" : "c", range: range, linewise: false, keys: keys, in: view, buffer: buffer)
            }
        case "s", "S", "Y":
            guard !isVisual else { break }
            let linewise = key != "s"
            let end = linewise ? buffer.vertical(from: start, lines: steps - 1, column: 0)
                               : buffer.walk(start, toward: line.contentEnd, steps: steps)
            let range = linewise ? buffer.lineSpan(start, end) : NSRange(location: start, length: end - start)
            apply(key == "Y" ? "y" : "c", range: range, linewise: linewise, keys: keys, in: view, buffer: buffer)
        case "x":
            let end = buffer.walk(start, toward: line.contentEnd, steps: steps)
            let range = isVisual ? view.selectedRange() : NSRange(location: start, length: end - start)
            apply("d", range: range, linewise: mode == .visualLine, keys: keys, in: view, buffer: buffer)
        case "i", "a", "I", "A", "o", "O":
            guard view.isEditable, !isVisual else { break }
            var position = start
            switch key {
            case "a": position = min(buffer.next(start), line.contentEnd)
            case "A": position = line.contentEnd
            case "I": position = buffer.firstNonblank(line)
            case "o", "O":
                position = key == "o" ? line.contentEnd : line.start
                let newline = buffer.lineEnding(at: start)
                view.breakUndoCoalescing()
                view.insertText(newline, replacementRange: NSRange(location: position, length: 0))
                if key == "o" { position += (newline as NSString).length }
            default: break
            }
            place(position, in: view)
            let openedLine = key == "o" || key == "O"
            beginInsert(keys, changed: openedLine, copies: steps,
                        separator: openedLine ? buffer.lineEnding(at: start) : "", in: view)
        case "p", "P":
            guard view.isEditable, !isVisual, let entry = readRegister() else { break }
            var position = key == "p" ? min(buffer.next(start), line.contentEnd) : start
            var insertion = entry.text
            var cursor = position
            if entry.linewise {
                let newline = buffer.lineEnding(at: start)
                position = key == "p" ? line.end : line.start
                let needsLeadingBreak = key == "p" && line.contentEnd == line.end
                insertion = needsLeadingBreak ? newline + entry.text : entry.text + newline
                cursor = position + (needsLeadingBreak ? (newline as NSString).length : 0)
            } else {
                cursor = position + bufferEndOfPaste(insertion)
            }
            if steps > 1 {
                guard canRepeat(insertion, count: steps) else { break }
                if entry.linewise {
                    let separator = buffer.lineEnding(at: start)
                    let payload = Array(repeating: entry.text, count: steps).joined(separator: separator)
                    insertion = key == "p" && line.contentEnd == line.end ? separator + payload : payload + separator
                } else {
                    insertion = String(repeating: insertion, count: steps)
                    cursor = position + bufferEndOfPaste(insertion)
                }
            }
            recordChange(keys)
            view.breakUndoCoalescing()
            view.insertText(insertion, replacementRange: NSRange(location: position, length: 0))
            place(cursor, in: view)
        case "u":
            if view.isEditable, !isVisual { view.undoManager?.undo() }
        case ":":
            if !isVisual { command = ""; mode = .command }
        default: break
        }
        cancelPending()
    }

    private func bufferEndOfPaste(_ insertion: String) -> Int {
        let text = insertion as NSString
        return text.length == 0 ? 0 : text.rangeOfComposedCharacterSequence(at: text.length - 1).location
    }

    private func replaceCharacters(with key: Character, at start: Int, count: Int, keys: [Character],
                                   in view: NSTextView, buffer: VimTextBuffer) {
        guard view.isEditable, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        let end = buffer.line(at: start).contentEnd
        var p = start
        for _ in 0..<count {
            guard p < end else { return }
            p = buffer.next(p)
        }
        let value = String(repeating: String(key), count: count)
        view.breakUndoCoalescing()
        view.insertText(value, replacementRange: NSRange(location: start, length: p - start))
        place(start + bufferEndOfPaste(value), in: view)
        recordChange(keys)
    }

    private func apply(_ op: Character, range: NSRange, linewise: Bool, keys: [Character], in view: NSTextView, buffer: VimTextBuffer) {
        let line = buffer.line(at: range.location)
        let wasVisual = isVisual
        let destination = registerName
        reset()
        guard op == "y" || view.isEditable else { return }
        var edit = range
        var value = buffer.text.substring(with: range)
        if linewise, value.last?.isNewline == true { value.removeLast() }
        if range.length > 0 || linewise { store(Register(text: value, linewise: linewise), in: destination) }
        if op == "y" {
            let location = wasVisual ? range.location : view.selectedRange().location
            place(buffer.normalPosition(location), in: view)
            return
        }
        let finalLine = buffer.line(at: max(range.location, NSMaxRange(range) - 1))
        var replacement = ""
        if linewise, op == "c", finalLine.end > finalLine.contentEnd {
            replacement = buffer.lineEnding(at: finalLine.start)
        } else if linewise, op == "d", finalLine.end == finalLine.contentEnd, line.start > 0 {
            // Deleting the unterminated last line also removes its preceding line break.
            let priorEnd = buffer.line(at: line.start - 1).contentEnd
            edit = NSRange(location: priorEnd, length: NSMaxRange(range) - priorEnd)
        }
        if edit.length > 0 {
            view.breakUndoCoalescing()
            view.insertText(replacement, replacementRange: edit)
            view.breakUndoCoalescing()
        }
        if op == "c" {
            place(edit.location, in: view)
            beginInsert(keys, changed: edit.length > 0, in: view)
        } else {
            if edit.length > 0 { recordChange(keys) }
            let position = buffer.normalPosition(min(edit.location, buffer.text.length))
            place(linewise ? buffer.firstNonblank(buffer.line(at: position)) : position, in: view)
        }
    }

    func finishSearch(cancel: Bool = false) {
        guard isSearching, let view = searchView else { return }
        let backwards = mode == .backwardSearch
        let needle = query.isEmpty ? lastSearch?.query : query
        reset()
        if !cancel, let needle {
            lastSearch = (needle, backwards)
            find(needle, backwards: backwards, in: view, count: 1)
        }
        view.window?.makeFirstResponder(view)
    }

    private func find(_ needle: String, backwards: Bool, in view: NSTextView, count: Int) {
        guard !needle.isEmpty, let text = view.textStorage?.mutableString else { return }
        let buffer = VimTextBuffer(text: text)
        var position = min(view.selectedRange().location, text.length)
        for _ in 0..<count {
            let boundary = backwards ? position : buffer.next(position)
            let before = NSRange(location: 0, length: boundary)
            let after = NSRange(location: boundary, length: text.length - boundary)
            let options = rc.config.searchOptions(for: needle, backwards: backwards)
            var match = text.range(of: needle, options: options, range: backwards ? before : after)
            if match.location == NSNotFound && rc.config.wrapScan {
                match = text.range(of: needle, options: options, range: NSRange(location: 0, length: text.length))
            }
            guard match.location != NSNotFound else {
                message = String(localized: "fileExplorer.search.noMatches", defaultValue: "No matches")
                return
            }
            position = buffer.normalPosition(match.location)
        }
        place(position, in: view)
    }

    private func updateVisualSelection(in view: NSTextView, buffer: VimTextBuffer) {
        let anchor = buffer.normalPosition(visualAnchor)
        let head = buffer.normalPosition(visualHead)
        let start = min(anchor, head)
        let range = mode == .visualLine ? buffer.lineSpan(start, max(anchor, head))
            : NSRange(location: start, length: buffer.next(max(anchor, head)) - start)
        view.setSelectedRange(range)
        view.scrollRangeToVisible(NSRange(location: head, length: 0))
    }

    private func place(_ position: Int, in view: NSTextView) {
        let range = NSRange(location: position, length: 0)
        view.setSelectedRange(range)
        view.scrollRangeToVisible(range)
    }
}

/// TextKit selections are UTF-16 offsets. Keep every motion on a composed-character boundary.
private struct VimTextBuffer {
    let text: NSString
    typealias Line = (start: Int, contentEnd: Int, end: Int)
    enum Kind { case space, word, punctuation }

    func line(at position: Int) -> Line {
        var start = 0, end = 0, contentEnd = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contentEnd,
                          for: NSRange(location: min(position, text.length), length: 0))
        return (start, contentEnd, end)
    }

    func next(_ position: Int) -> Int {
        guard position < text.length else { return text.length }
        if text.character(at: position) == 13, position + 1 < text.length, text.character(at: position + 1) == 10 {
            return position + 2
        }
        return NSMaxRange(text.rangeOfComposedCharacterSequence(at: position))
    }

    func previous(_ position: Int) -> Int {
        guard position > 0 else { return 0 }
        if position >= 2, text.character(at: position - 1) == 10, text.character(at: position - 2) == 13 {
            return position - 2
        }
        return text.rangeOfComposedCharacterSequence(at: position - 1).location
    }

    var lastLineStart: Int { line(at: previous(text.length)).start }

    func normalPosition(_ position: Int) -> Int {
        let p = min(position, text.length)
        let row = line(at: p)
        if p >= row.contentEnd, row.start < row.contentEnd { return previous(row.contentEnd) }
        return p < text.length ? text.rangeOfComposedCharacterSequence(at: p).location : p
    }

    func firstNonblank(_ row: Line) -> Int {
        var p = row.start
        while p < row.contentEnd && kind(at: p) == .space { p = next(p) }
        return p == row.contentEnd ? normalPosition(p) : p
    }

    func lineSpan(_ a: Int, _ b: Int) -> NSRange {
        let start = line(at: min(a, b)).start
        return NSRange(location: start, length: line(at: max(a, b)).end - start)
    }

    func lineEnding(at position: Int) -> String {
        var row = line(at: position)
        if row.contentEnd == row.end && row.start > 0 { row = line(at: previous(row.start)) }
        guard row.contentEnd < row.end else { return "\n" }
        return text.substring(with: NSRange(location: row.contentEnd, length: row.end - row.contentEnd))
    }

    func walk(_ start: Int, toward limit: Int, steps: Int) -> Int {
        var p = start
        for _ in 0..<steps {
            if p == limit { break }
            p = p < limit ? next(p) : previous(p)
        }
        return p
    }

    func column(at position: Int) -> Int {
        var p = line(at: position).start, column = 0
        while p < position { p = next(p); column += 1 }
        return column
    }

    func vertical(from start: Int, lines: Int, column: Int) -> Int {
        var row = line(at: start)
        for _ in 0..<abs(lines) {
            if lines > 0 && row.end < text.length { row = line(at: row.end) }
            else if lines < 0 && row.start > 0 { row = line(at: previous(row.start)) }
            else { break }
        }
        return walk(row.start, toward: normalPosition(row.contentEnd), steps: column)
    }

    func kind(at position: Int, big: Bool = false) -> Kind {
        let range = text.rangeOfComposedCharacterSequence(at: position)
        guard let scalar = text.substring(with: range).unicodeScalars.first else { return .space }
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return .space }
        return big || scalar == "_" || CharacterSet.alphanumerics.contains(scalar) ? .word : .punctuation
    }

    func characterTarget(_ needle: Character, from position: Int, forward: Bool,
                         till: Bool, repeating: Bool, count: Int) -> Int? {
        let row = line(at: position)
        var p = position
        if repeating && till { p = forward ? next(p) : previous(p) }
        for _ in 0..<count {
            repeat {
                if forward {
                    p = next(p)
                    if p >= row.contentEnd { return nil }
                } else {
                    if p <= row.start { return nil }
                    p = previous(p)
                }
            } while text.substring(with: NSRange(location: p, length: next(p) - p)) != String(needle)
        }
        return till ? (forward ? previous(p) : next(p)) : p
    }

    // Vim's bracket motions skip delimiters inside balanced double quotes.
    // Cache one line while scanning so a large file need not be tokenized.
    private struct QuotedSpans {
        let buffer: VimTextBuffer
        private var current: NSRange?
        private var spans = IndexSet()

        init(_ buffer: VimTextBuffer) { self.buffer = buffer }

        mutating func contains(_ p: Int) -> Bool {
            if let current, NSLocationInRange(p, current) { return spans.contains(p) }
            let row = buffer.line(at: p)
            current = NSRange(location: row.start, length: row.end - row.start)
            spans.removeAll()
            var opening: Int?
            var escaped = false
            for i in row.start..<row.contentEnd {
                let c = buffer.text.character(at: i)
                if escaped { escaped = false; continue }
                if c == 92 { escaped = true; continue }
                if c == 34 {
                    if let start = opening {
                        spans.insert(integersIn: start...i)
                        opening = nil
                    } else { opening = i }
                }
            }
            return spans.contains(p)
        }
    }

    private func mate(of start: Int, opening: unichar, closing: unichar) -> Int? {
        let forward = text.character(at: start) == opening
        var quotes = QuotedSpans(self)
        let quoted = quotes.contains(start)
        var depth = 0
        var p = start
        while p >= 0 && p < text.length {
            let c = text.character(at: p)
            if (c == opening || c == closing), quotes.contains(p) == quoted {
                depth += c == opening ? 1 : -1
                if depth == 0 { return p }
            }
            p += forward ? 1 : -1
        }
        return nil
    }

    func matchingBracket(from position: Int) -> Int? {
        let end = line(at: position).contentEnd
        for p in position..<max(position, end) {
            switch text.character(at: p) {
            case 40, 41: return mate(of: p, opening: 40, closing: 41)
            case 91, 93: return mate(of: p, opening: 91, closing: 93)
            case 123, 125: return mate(of: p, opening: 123, closing: 125)
            default: continue
            }
        }
        return nil
    }

    func textObject(_ key: Character, at position: Int, around: Bool, count: Int) -> NSRange? {
        switch key {
        case "w", "W": return wordObject(at: position, around: around, count: count, big: key == "W")
        case "\"", "'", "\u{60}":
            return quoteObject(UInt16(key.asciiValue!), at: position, around: around, count: count)
        case "(", ")", "b": return blockObject(40, 41, at: position, around: around, count: count)
        case "[", "]": return blockObject(91, 93, at: position, around: around, count: count)
        case "{", "}", "B": return blockObject(123, 125, at: position, around: around, count: count)
        case "<", ">": return blockObject(60, 62, at: position, around: around, count: count)
        default: return nil
        }
    }

    private func quoteObject(_ quote: unichar, at position: Int, around: Bool, count: Int) -> NSRange? {
        let row = line(at: position)
        var opening: Int?
        var escaped = false
        for i in row.start..<row.contentEnd {
            let character = text.character(at: i)
            if escaped { escaped = false; continue }
            if character == 92 { escaped = true; continue }
            guard character == quote else { continue }
            guard let start = opening else { opening = i; continue }
            opening = nil
            guard i >= position else { continue }
            if !around && count == 1 { return NSRange(location: start + 1, length: i - start - 1) }
            var lo = start, hi = i + 1
            if around {
                while hi < row.contentEnd && kind(at: hi) == .space { hi = next(hi) }
                if hi == i + 1 {
                    while lo > row.start && kind(at: previous(lo)) == .space { lo = previous(lo) }
                }
            }
            return NSRange(location: lo, length: hi - lo)
        }
        return nil
    }

    private func blockObject(_ open: unichar, _ close: unichar, at position: Int,
                             around: Bool, count: Int) -> NSRange? {
        var p = min(position, text.length - 1)
        var depth = 0
        var levels = count
        var opening: Int?
        var quotes = QuotedSpans(self)
        let cursorQuoted = p >= 0 && quotes.contains(p)
        while p >= 0 {
            let c = text.character(at: p)
            if (c == open || c == close) && !cursorQuoted && quotes.contains(p) { p -= 1; continue }
            if c == close && p != position { depth += 1 }
            if c == open {
                if depth > 0 { depth -= 1 }
                else {
                    levels -= 1
                    if levels == 0 { opening = p; break }
                }
            }
            p -= 1
        }
        if opening == nil && levels == count && count == 1 {
            // Vim also accepts an upcoming block when the cursor precedes it.
            let end = line(at: position).contentEnd
            opening = (position..<max(position, end)).first { text.character(at: $0) == open }
        }
        guard let start = opening, let end = mate(of: start, opening: open, closing: close) else { return nil }
        if around { return NSRange(location: start, length: end - start + 1) }
        let first = line(at: start), last = line(at: end)
        var lo = start + 1, hi = end
        if first.start != last.start {
            if lo == first.contentEnd { lo = first.end }
            if firstNonblank(last) == end {
                // A closing delimiter on its own line stays with its indentation.
                hi = lo == first.end ? last.start : previous(last.start)
            }
        }
        return NSRange(location: lo, length: max(0, hi - lo))
    }

    func wordObject(at position: Int, around: Bool, count: Int, big: Bool) -> NSRange? {
        let row = line(at: position)
        guard position < row.contentEnd else { return nil }
        let category = kind(at: position, big: big)
        var start = position
        while start > row.start && kind(at: previous(start), big: big) == category { start = previous(start) }
        var end = position
        while end < row.contentEnd && kind(at: end, big: big) == category { end = next(end) }
        for _ in 1..<count {
            while end < row.contentEnd && kind(at: end, big: big) == .space { end = next(end) }
            guard end < row.contentEnd else { break }
            let following = kind(at: end, big: big)
            while end < row.contentEnd && kind(at: end, big: big) == following { end = next(end) }
        }
        if around {
            if category == .space && end < row.contentEnd {
                let following = kind(at: end, big: big)
                while end < row.contentEnd && kind(at: end, big: big) == following { end = next(end) }
            } else if end < row.contentEnd && kind(at: end, big: big) == .space {
                while end < row.contentEnd && kind(at: end, big: big) == .space { end = next(end) }
            } else {
                while start > row.start && kind(at: previous(start), big: big) == .space { start = previous(start) }
            }
        }
        return NSRange(location: start, length: end - start)
    }

    func word(from start: Int, motion: Character, steps: Int, changeWord: Bool, big: Bool) -> Int {
        var p = start
        for iteration in 0..<steps {
            if motion == "b" {
                guard p > 0 else { break }
                p = previous(p)
                while p > 0 && kind(at: p, big: big) == .space { p = previous(p) }
                let category = kind(at: p, big: big)
                while p > 0 && kind(at: previous(p), big: big) == category { p = previous(p) }
            } else if motion == "e" {
                if !changeWord || iteration > 0 { p = next(p) }
                while p < text.length && kind(at: p, big: big) == .space { p = next(p) }
                guard p < text.length else { return previous(text.length) }
                let category = kind(at: p, big: big)
                while next(p) < text.length && kind(at: next(p), big: big) == category { p = next(p) }
            } else {
                guard p < text.length else { break }
                let category = kind(at: p, big: big)
                while p < text.length && kind(at: p, big: big) == category { p = next(p) }
                while p < text.length && kind(at: p, big: big) == .space { p = next(p) }
            }
        }
        return p
    }
}
