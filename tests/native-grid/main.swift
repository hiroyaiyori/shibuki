import Foundation

// The real resolver consumes Character indices. The fixture supplies the same
// selection boundaries and inclusive UTF-8 strings the Ghostty C API uses.
let surface = UnsafeMutableRawPointer(bitPattern: 1)!
let resolver = RemoteTerminalPathResolver()
var checked = 0

func check(_ line: String, token: String, column: Int, row: Int) {
    let range = line.range(of: token)!
    var cell = column
    for index in line[range].indices {
        let glyph = line[index]
        let width = ["日", "本"].contains(String(glyph)) ? 2 : 1
        let x = cell % 24
        let y = row + cell / 24
        let before = "non-target.md\n" + String(line[...index])
        let after = String(line[index...]) + "\nother.md"
        grid_fixture_set(UInt16(x), UInt16(y), UInt16(width), String(glyph), before, after)
        for offset in 0..<width {
            guard let hit = TerminalGridPath.snapshot(
                surface: surface, x: 5 + 8 * (Double(x + offset) + 0.5), y: 3 + 16 * (Double(y) + 0.5)
            ) else { fatalError("No hit at (\(x + offset), \(y))") }
            precondition(hit.line == line && hit.column == line.distance(from: line.startIndex, to: index))
            let paths = resolver.candidates(tokens: resolver.tokens(in: hit.line, column: hit.column),
                                            workingDirectory: "/app", homeDirectory: nil, remoteHost: "test")
            let expected = token.hasPrefix("/") ? token : "/app/" + token
            precondition(paths.contains(expected), "Missing \(token) at \(hit.column): \(paths)")
            if ["a.md", "b.md"].contains(token) {
                precondition(paths.first(where: { ["/app/a.md", "/app/b.md"].contains($0) }) == expected)
            }
            checked += 1
        }
        cell += width
    }
}
check("調査結果  a.md  b.md", token: "a.md", column: 10, row: 1)
check("調査結果  a.md  b.md", token: "b.md", column: 16, row: 1)
check("a.md  b.md", token: "a.md", column: 0, row: 1)
check("a.md  b.md", token: "b.md", column: 6, row: 1)
check("日本.md  cafe\u{301}.md", token: "日本.md", column: 0, row: 1)
check("日本.md  cafe\u{301}.md", token: "cafe\u{301}.md", column: 9, row: 1)
let path = "tmp/investigate/sample-notes-review/AB_RESULT.md"
check("⎿  " + path, token: path, column: 3, row: 1)
let movie = "/usr/src/app/sample-backend/static/video_generate/generated_video_component-0000001-12345678-1234-4321-8000-123456789abc/full_vid.mp4"
check("⎿  " + movie, token: movie, column: 3, row: 1)
func checkHerdr(_ rows: [String], row: Int, cell: Int, expected: String, paneWidth: Int) {
    let divider = "    │"
    let text = rows[row]
    let i = text.index(text.startIndex, offsetBy: cell)
    let before = (rows[..<row].map { divider + $0 } + [divider + String(text[...i])]).joined(separator: "\n")
    let after = ([String(text[i...])] + rows.dropFirst(row + 1).map { divider + $0 }).joined(separator: "\n")
    guard let hit = TerminalGridPath.join(before: before, after: after, glyph: String(text[i]),
                                           cellColumn: divider.count + cell, columns: divider.count + paneWidth)
    else { fatalError("Missing herdr hit") }
    let paths = resolver.candidates(tokens: TerminalGridPath.tokens(in: hit.line, column: hit.column),
                                    workingDirectory: "/app", homeDirectory: nil, remoteHost: "test")
    precondition(paths.first == expected, "Wrong herdr hit: \(paths)")
    checked += 1
}
// ls columns in an SSH host shell use the same measured cells as a container.
check("日本.txt    Makefile", token: "Makefile", column: 12, row: 1)
check("日本  .env  Dockerfile", token: ".env", column: 6, row: 1)
let prose = "約1GB、tmp/analysis_example/gradient_sample_case/testclip/media/)"
let clicked = prose.range(of: "testclip")!.lowerBound
let words = TerminalGridPath.tokens(in: prose, column: prose.distance(from: prose.startIndex, to: clicked))
precondition(resolver.candidates(tokens: words, workingDirectory: "/repo", homeDirectory: nil, remoteHost: "demo")
    .contains("/repo/tmp/analysis_example/gradient_sample_case/testclip/media/"))
let directory = "tmp/investigate/sample-notes-review/"
for cell in 0..<directory.count {
    checkHerdr(["", directory, ""], row: 1, cell: cell, expected: "/app/" + directory, paneWidth: 68)
}
// Three rows captured in a live herdr pane, including the single margin cell.
let fragments = ["  /usr/src/app/sample-backend/static/video_generate/generated_video",
                 "_component-0000001-12345678-1234-4321-8000-123456789abc/full_vid.mp", "4"]
let captured = [""] + fragments.map { $0.padding(toLength: 68, withPad: " ", startingAt: 0) } + ["shell$ "]
for (r, fragment) in fragments.enumerated() {
    for cell in (r == 0 ? 2 : 0)..<fragment.count {
        checkHerdr(captured, row: r + 1, cell: cell, expected: movie, paneWidth: 68)
    }
}
checkHerdr(["aaaaa.md", "/next.md", ""], row: 1, cell: 3, expected: "/next.md", paneWidth: 8)
// Claude's output pane indents both rows and draws its scroll track immediately
// after the last printable column, including on continuation rows.
let pdfStart = "/usr/src/app/sample-backend/tmp/investigate/sample-document-preview-case/s3/sampleguide__bo"
let pdfEnd = "ok.pdf"
let framedWidth = 2 + pdfStart.count
func framed(_ text: String) -> String {
    ("  " + text).padding(toLength: framedWidth, withPad: " ", startingAt: 0) + "▕ "
}
let pdfRows = [framed(""), framed(pdfStart), framed(pdfEnd), framed("")]
for (row, fragment) in [pdfStart, pdfEnd].enumerated() {
    for cell in fragment.indices {
        checkHerdr(pdfRows, row: row + 1, cell: 2 + fragment.distance(from: fragment.startIndex, to: cell),
                   expected: pdfStart + pdfEnd, paneWidth: framedWidth + 2)
    }
}
// A directory is identified by the filesystem, with or without a trailing slash.
for suffix in ["oks/", "oks", "oks.v2", "oks/nested"] {
    let rows = [framed(""), framed(pdfStart), framed(suffix), framed("")]
    for (row, fragment) in [pdfStart, suffix].enumerated() {
        for offset in 0..<fragment.count {
            checkHerdr(rows, row: row + 1, cell: 2 + offset,
                       expected: pdfStart + suffix, paneWidth: framedWidth + 2)
        }
    }
}
checkHerdr(["12345678", "/new-dir", ""], row: 1, cell: 2, expected: "/new-dir", paneWidth: 8)
checkHerdr(["/end.pdf", "/new-dir", ""], row: 1, cell: 2, expected: "/new-dir", paneWidth: 8)
checkHerdr(["tmp/repo", "rts", ""], row: 1, cell: 1, expected: "/app/tmp/reports", paneWidth: 8)
let quoted = TerminalGridPath.tokens(in: "「docs」を参照", column: 2)
precondition(quoted.first == "「docs」を参照" && quoted.contains("docs"))
precondition(!TerminalGridPath.tokens(in: "説明、次へ。", column: 3).contains("次へ"))
checkHerdr([framed("tmp/short"), framed("separate.pdf"), framed("")], row: 1, cell: 3,
           expected: "/app/separate.pdf", paneWidth: framedWidth + 2)
check("  tmp/investigate/", token: "tmp/investigate/", column: 2, row: 1)
precondition(TerminalGridPath.snapshot(surface: surface, x: 4, y: 7) == nil)
precondition(TerminalGridPath.snapshot(surface: surface, x: 10, y: 195) == nil)
precondition(TerminalGridPath.join(before: "a", after: "b", glyph: "a") == nil)
print("\(checked) grid cells passed")
