
import AppKit

struct FileEditorVimRC {
    enum Context { case normal, insert, visual }

    final class Node {
        var children: [String: Node] = [:]
        var replacement: [String]?
    }

    struct InvalidLine: LocalizedError {
        let line: Int
        let reason: String
        var errorDescription: String? { "vimrc (\(line)): \(reason)" }
    }

    var ignoreCase = false
    var smartCase = false
    var wrapScan = true
    var timeoutMS = 1000
    let mappings: [Context: Node] = [.normal: Node(), .insert: Node(), .visual: Node()]

    init() {
        setMapping(["j", "j"], to: ["<esc>"], in: .insert)
    }

    private func setMapping(_ keys: [String], to replacement: [String], in context: Context) {
        var node = mappings[context]!
        for key in keys {
            if node.children[key] == nil { node.children[key] = Node() }
            node = node.children[key]!
        }
        node.replacement = replacement
    }

    static func parse(_ source: String) throws -> Self {
        var result = Self()
        var leader = "\\"
        for (index, raw) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty && !line.hasPrefix("\"") else { continue }
            func invalid(_ reason: String) -> InvalidLine { InvalidLine(line: index + 1, reason: reason) }
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let args = fields.count == 2 ? String(fields[1]) : ""
            switch fields[0] {
            case "let":
                let pair = args.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, ["mapleader", "g:mapleader"].contains(pair[0]),
                      let quote = pair[1].first, quote == "\"" || quote == "'", pair[1].last == quote,
                      pair[1].count >= 3 else { throw invalid("let mapleader = \" \"") }
                let value = String(pair[1].dropFirst().dropLast())
                leader = value == "\\\\" && quote == "\"" ? "\\" : value
            case "set":
                let options = args.split(whereSeparator: \.isWhitespace).prefix { !$0.hasPrefix("\"") }
                guard !options.isEmpty else { throw invalid("set …") }
                for option in options {
                    switch option {
                    case "ic", "ignorecase": result.ignoreCase = true
                    case "noic", "noignorecase": result.ignoreCase = false
                    case "scs", "smartcase": result.smartCase = true
                    case "noscs", "nosmartcase": result.smartCase = false
                    case "ws", "wrapscan": result.wrapScan = true
                    case "nows", "nowrapscan": result.wrapScan = false
                    default:
                        let pair = option.split(separator: "=", maxSplits: 1)
                        guard pair.count == 2, ["tm", "timeoutlen"].contains(pair[0]),
                              let ms = Int(pair[1]), (0...60000).contains(ms) else { throw invalid(String(option)) }
                        result.timeoutMS = ms
                    }
                }
            case "nnoremap", "inoremap", "vnoremap", "xnoremap":
                let parts = args.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard parts.count == 2,
                      let lhs = tokens(String(parts[0]), leader: leader), !lhs.isEmpty, lhs.count <= 64,
                      let rhs = tokens(String(parts[1]), leader: leader), rhs.count <= 2048 else {
                    throw invalid(String(line.prefix(80)))
                }
                let context: Context = fields[0] == "nnoremap" ? .normal : fields[0] == "inoremap" ? .insert : .visual
                result.setMapping(lhs, to: rhs, in: context)
            default: throw invalid(String(fields[0]))
            }
        }
        return result
    }

    private static func tokens(_ source: String, leader: String) -> [String]? {
        var keys: [String] = []
        var text = source[...]
        while let c = text.popFirst() {
            guard c == "<", let end = text.firstIndex(of: ">") else { keys.append(String(c)); continue }
            let notation = text[..<end].lowercased()
            text = text[text.index(after: end)...]
            switch notation {
            case "leader": keys += leader.map(String.init)
            case "space": keys.append(" ")
            case "lt": keys.append("<")
            case "bar": keys.append("|")
            case "bslash": keys.append("\\")
            case "nop": break
            case "esc", "c-[": keys.append("<esc>")
            case "cr", "return", "enter": keys.append("<cr>")
            case "bs", "backspace": keys.append("<bs>")
            case "tab", "left", "right", "up", "down": keys.append("<\(notation)>")
            default:
                guard notation.hasPrefix("c-"), notation.count == 3,
                      let key = notation.last, key.isASCII && key.isLetter else { return nil }
                keys.append("<\(notation)>")
            }
        }
        return keys
    }

    func searchOptions(for query: String, backwards: Bool) -> NSString.CompareOptions {
        var options: NSString.CompareOptions = backwards ? [.literal, .backwards] : [.literal]
        if ignoreCase && !(smartCase && query.contains(where: \.isUppercase)) { options.insert(.caseInsensitive) }
        return options
    }
}

@MainActor
final class FileEditorVimRCStore {
    static let shared = FileEditorVimRCStore(url: NmuxVimRCFile.url)
    let url: URL
    private(set) var config = FileEditorVimRC()
    private(set) var error: String?
    private(set) var generation = 0
    private var nextCheck = 0.0
    private struct Stamp: Equatable { let time: Date?; let size: Int?; let inode: UInt64? }
    private var stamp: Stamp?

    init(url: URL) { self.url = url; reload(force: true) }

    func reload(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextCheck else { return }
        nextCheck = now + 0.5
        do {
            let path = url.resolvingSymlinksInPath()
            let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
            let next = Stamp(time: attrs[.modificationDate] as? Date, size: attrs[.size] as? Int,
                             inode: attrs[.systemFileNumber] as? UInt64)
            guard force || next != stamp else { return }
            stamp = next
            guard attrs[.type] as? FileAttributeType == .typeRegular, let size = next.size, size <= 262144 else {
                throw CocoaError(.fileReadTooLarge)
            }
            config = try FileEditorVimRC.parse(String(contentsOf: path, encoding: .utf8))
            error = nil
            generation += 1
        } catch let problem as CocoaError where problem.code == .fileReadNoSuchFile || problem.code == .fileNoSuchFile {
            if stamp != nil || error != nil { config = FileEditorVimRC(); generation += 1 }
            stamp = nil
            error = nil
        } catch let problem {
            error = problem is FileEditorVimRC.InvalidLine ? problem.localizedDescription : "vimrc: " + problem.localizedDescription
        }
    }
}
