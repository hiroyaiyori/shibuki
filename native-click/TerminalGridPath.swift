import Foundation

enum TerminalGridPath {
    /// Keep literal filenames first, then try the part of Japanese prose under the pointer.
    static func tokens(in line: String, column: Int) -> [String] {
        let resolver = RemoteTerminalPathResolver()
        let originals = resolver.tokens(in: line, column: column)
        guard column >= 0, column < line.count else { return originals }
        let separators: Set<Character> = ["、", "。", "：", "「", "」", "（", "）", "【", "】"]
        let index = line.index(line.startIndex, offsetBy: column)
        guard !separators.contains(line[index]) else { return originals }
        let start = line[..<index].lastIndex(where: separators.contains).map { line.index(after: $0) } ?? line.startIndex
        let end = line[index...].firstIndex(where: separators.contains) ?? line.endIndex
        guard start != line.startIndex || end != line.endIndex else { return originals }
        let extra = resolver.tokens(in: String(line[start..<end]), column: line.distance(from: start, to: index))
        let quoted = start > line.startIndex && end < line.endIndex
            && line[line.index(before: start)] == "「" && line[end] == "」"
        return originals + extra.filter { (quoted || $0.contains("/")) && !originals.contains($0) }
    }

    /// The pointer is in Ghostty's logical points, measured from the top left.
    static func snapshot(surface: ghostty_surface_t, x: Double, y: Double) -> (line: String, column: Int)? {
        var grid = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &grid),
              grid.cell_width > 0, grid.cell_height > 0 else { return nil }
        let cx = (x - grid.padding_left) / grid.cell_width
        let cy = (y - grid.padding_top) / grid.cell_height
        guard cx >= 0, cx < Double(grid.columns), cy >= 0, cy < Double(grid.rows) else { return nil }

        var col: UInt16 = 0, row: UInt16 = 0, width: UInt16 = 0
        guard ghostty_surface_resolve_viewport_cell(surface, UInt16(cx), UInt16(cy), &col, &row, &width),
              width > 0, Int(col) + Int(width) <= Int(grid.columns) else { return nil }
        func point(_ x: UInt16, _ y: UInt16) -> ghostty_point_s {
            ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(x), y: UInt32(y))
        }
        func read(_ first: ghostty_point_s, _ last: ghostty_point_s) -> String? {
            let selection = ghostty_selection_s(top_left: first, bottom_right: last, rectangle: false)
            var text = ghostty_text_s()
            guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
            defer { ghostty_surface_free_text(surface, &text) }
            guard let ptr = text.text, text.text_len > 0 else { return nil }
            return String(decoding: Data(bytes: ptr, count: Int(text.text_len)), as: UTF8.self)
        }
        let start = point(col, row)
        let end = point(col + (width - 1), row)
        guard let glyph = read(start, end), glyph.count == 1,
              let before = read(point(0, 0), end),
              let after = read(start, point(grid.columns - 1, grid.rows - 1)) else { return nil }
        return join(before: before, after: after, glyph: glyph, cellColumn: Int(col), columns: Int(grid.columns))
    }

    /// Ghostty joins soft wraps when serializing a selection. Hard line breaks
    /// remain in the text. Both selections include the same complete glyph.
    static func join(before: String, after: String, glyph: String,
                     cellColumn: Int = 0, columns: Int = 0) -> (line: String, column: Int)? {
        let preceding = before.split(separator: "\n", omittingEmptySubsequences: false)
        let following = after.split(separator: "\n", omittingEmptySubsequences: false)
        guard glyph.count == 1, glyph != "\n", glyph != "\r",
              let left = preceding.last, let right = following.first,
              left.hasSuffix(glyph), right.hasPrefix(glyph) else { return nil }
        let plain = (line: String(left) + right.dropFirst(), column: left.count - 1)
        // herdr draws a vertical divider even on empty rows. Match it on a
        // neighbouring row so a box-drawing character inside a filename survives.
        let bars: Set<Character> = ["│", "┃", "║"]
        guard let bar = left.lastIndex(where: bars.contains) else { return plain }
        let gutter = left.distance(from: left.startIndex, to: bar)
        let divider = left[bar]
        func paneText(_ row: Substring) -> Substring? {
            guard let i = row.index(row.startIndex, offsetBy: gutter, limitedBy: row.endIndex),
                  i < row.endIndex, row[i] == divider else { return nil }
            return row[row.index(after: i)...]
        }
        let above = preceding.dropLast().reversed()
        let below = following.dropFirst()
        guard above.first.flatMap(paneText) != nil || below.first.flatMap(paneText) != nil else { return plain }
        guard left.last != divider else { return nil }
        let prefix = left[left.index(after: bar)...]
        let rawRow = String(prefix) + right.dropFirst()
        var column = prefix.count - 1
        func trimPadding(_ text: Substring) -> Substring {
            text.dropLast(text.reversed().prefix(while: { $0 == " " }).count)
        }
        // In Claude's herdr pane, the rightmost cells can contain a scroll
        // track and a margin. Only strip a track at the same edge on each row.
        let trimmed = trimPadding(rawRow[...])
        let track = trimmed.last == "▕" ? trimmed.count - 1 : nil
        func body(_ row: Substring) -> Substring? {
            guard let track else { return row }
            let trimmed = trimPadding(row)
            guard trimmed.count == track + 1, trimmed.last == "▕" else { return nil }
            return trimmed.dropLast()
        }
        guard let current = body(rawRow[...]), column < current.count else { return nil }
        var line = String(current)
        let singleRow = (line: line, column: column)
        guard prefix.utf8.count == prefix.count else { return singleRow }
        let paneWidth = track ?? (columns - (cellColumn + 1 - prefix.count))
        func pathByte(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber || "/._~-".contains(c))
        }
        guard let clicked = glyph.first, pathByte(clicked) else { return singleRow }
        let extensions: Set<String> = ["mp4", "mov", "m4v", "webm", "png", "jpg", "jpeg", "webp", "gif",
                                       "avif", "bmp", "md", "markdown", "txt", "log", "pdf", "mp3", "m4a", "wav"]
        func wrap(_ first: Substring, _ second: Substring) -> (head: Substring, skip: Int)? {
            let head = trimPadding(first)
            guard paneWidth > 2, (paneWidth - 1...paneWidth).contains(head.count),
                  head.allSatisfy(\.isASCII), let last = head.last, pathByte(last) else { return nil }
            let skip = track != nil ? second.prefix(while: { $0 == " " }).count : 0
            guard skip == 0 || (skip == first.prefix(while: { $0 == " " }).count),
                  let next = second.dropFirst(skip).first, pathByte(next) else { return nil }
            let word = head.reversed().prefix(while: pathByte).reversed()
            guard !extensions.contains((String(word) as NSString).pathExtension.lowercased()) else { return nil }
            return (head, skip)
        }
        var firstRow = current
        for row in above.prefix(12) {
            guard let previous = paneText(row).flatMap(body),
                  let boundary = wrap(previous, firstRow) else { break }
            line = String(boundary.head) + line.dropFirst(boundary.skip)
            column += boundary.head.count - boundary.skip
            firstRow = previous
        }
        var lastRow = current
        for row in below.prefix(12) {
            guard let next = paneText(row).flatMap(body),
                  let boundary = wrap(lastRow, next) else { break }
            line = String(trimPadding(line[...])) + next.dropFirst(boundary.skip)
            lastRow = next
        }
        guard line != singleRow.line else { return singleRow }
        let hit = line.index(line.startIndex, offsetBy: column)
        let token = String(line[..<hit].reversed().prefix(while: pathByte).reversed())
            + line[hit...].prefix(while: pathByte)
        guard token.contains("/") else { return singleRow }
        if !token.hasSuffix("/") && !extensions.contains((token as NSString).pathExtension.lowercased()) {
            // Directories often have no suffix. Require a path on the first row
            // so a fresh absolute path doesn't consume an unrelated line above it.
            let head = String(trimPadding(firstRow).reversed().prefix(while: pathByte).reversed())
            guard head.contains("/"), token.hasPrefix(head), token.count > head.count else { return singleRow }
        }
        return (line, column)
    }
}
