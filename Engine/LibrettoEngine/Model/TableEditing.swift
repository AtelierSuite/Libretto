import Foundation

/// Changes to a table's structure and text, as the table panel makes them.
public enum TableEditing: Sendable {
    @discardableResult
    public static func setText(_ text: String, row: Int, cell: Int, in table: inout Table) -> Bool {
        guard table.rows.indices.contains(row), table.rows[row].cells.indices.contains(cell) else { return false }
        let old = Array(table.rows[row].cells[cell].plainText.unicodeScalars), new = Array(text.unicodeScalars)
        guard old != new else { return true }
        let start = zip(old, new).prefix { $0 == $1 }.count
        let kept = zip(old[start...].reversed(), new[start...].reversed()).prefix { $0 == $1 }.count
        let lines = new[start..<(new.count - kept)].split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)) }
        var blocks = table.rows[row].cells[cell].blocks
        if blocks.flatMap(\.paragraphs).isEmpty {
            blocks.append(.paragraph(Paragraph()))
        }
        if replaceText(in: start..<(old.count - kept), with: lines, blocks: &blocks) {
            table.rows[row].cells[cell].blocks = blocks
            return true
        }
        let allLines = new.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)) }
        if replaceMatchingLines(in: &blocks, with: allLines) {
            table.rows[row].cells[cell].blocks = blocks
            return true
        }
        return false
    }

    private static func replaceMatchingLines(in blocks: inout [Block], with newLines: [String]) -> Bool {
        let oldCount = blocks.flatMap(\.paragraphs).reduce(0) { $0 + lineCount(of: $1) }
        guard oldCount == newLines.count else { return false }
        var cursor = 0
        return applyLines(newLines, cursor: &cursor, blocks: &blocks) && cursor == newLines.count
    }

    private static func lineCount(of paragraph: Paragraph) -> Int {
        paragraph.plainText.unicodeScalars.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
    }

    private static func applyLines(_ newLines: [String], cursor: inout Int, blocks: inout [Block]) -> Bool {
        var index = 0
        while index < blocks.count {
            switch blocks[index] {
            case .paragraph(let paragraph):
                let count = lineCount(of: paragraph)
                let target = newLines[cursor..<(cursor + count)].joined(separator: "\n")
                cursor += count
                if target != paragraph.plainText {
                    let old = Array(paragraph.plainText.unicodeScalars), new = Array(target.unicodeScalars)
                    let start = zip(old, new).prefix { $0 == $1 }.count
                    let kept = zip(old[start...].reversed(), new[start...].reversed()).prefix { $0 == $1 }.count
                    let lines = new[start..<(new.count - kept)].split(separator: "\n", omittingEmptySubsequences: false)
                        .map { String(String.UnicodeScalarView($0)) }
                    var single: [Block] = [.paragraph(paragraph)]
                    guard replaceText(in: start..<(old.count - kept), with: lines, blocks: &single) else { return false }
                    blocks.replaceSubrange(index...index, with: single)
                    index += single.count
                    continue
                }
            case .table(var table):
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices where !table.rows[row].cells[cell].blocks.flatMap(\.paragraphs).isEmpty {
                        guard applyLines(newLines, cursor: &cursor, blocks: &table.rows[row].cells[cell].blocks) else { return false }
                    }
                }
                blocks[index] = .table(table)
            case .preserved:
                break
            }
            index += 1
        }
        return true
    }

    /// Whether the range could be replaced: text can't be joined across the edge of a nested table.
    @discardableResult
    private static func replaceText(in range: Range<Int>, with lines: [String], blocks: inout [Block]) -> Bool {
        var spans: [(index: Int, range: ClosedRange<Int>)] = []
        var offset = 0
        for (index, block) in blocks.enumerated() where !block.paragraphs.isEmpty {
            let length = textLength(of: [block])
            spans.append((index, offset...(offset + length)))
            offset += length + 1
        }
        guard let first = spans.first(where: { $0.range.contains(range.lowerBound) }),
              let last = spans.first(where: { $0.range.contains(range.upperBound) }) else { return false }
        if first.index == last.index, case .table(var table) = blocks[first.index] {
            var start = first.range.lowerBound
            for row in table.rows.indices {
                for cell in table.rows[row].cells.indices where !table.rows[row].cells[cell].blocks.flatMap(\.paragraphs).isEmpty {
                    let end = start + textLength(of: table.rows[row].cells[cell].blocks)
                    if range.lowerBound >= start, range.upperBound <= end {
                        let local = (range.lowerBound - start)..<(range.upperBound - start)
                        guard replaceText(in: local, with: lines, blocks: &table.rows[row].cells[cell].blocks) else { return false }
                        blocks[first.index] = .table(table)
                        return true
                    }
                    start = end + 1
                }
            }
            return false
        }
        var replaced: [Paragraph] = []
        var others: [Block] = []
        for block in blocks[first.index...last.index] {
            switch block {
            case .paragraph(let paragraph): replaced.append(paragraph)
            case .preserved: others.append(block)
            case .table: return false
            }
        }
        let head = split(replaced[0].inlines, at: range.lowerBound - first.range.lowerBound)
        let tail = split(replaced[replaced.count - 1].inlines, at: range.upperBound - last.range.lowerBound)
        let removed = replaced.count == 1
            ? split(head.after, at: range.count).before
            : head.after + replaced.dropFirst().dropLast().flatMap(\.inlines) + tail.before
        let isText = { (inline: Inline) in if case .text = inline.content { return true } else { return false } }
        let model = removed.first(where: isText) ?? head.before.last(where: isText) ?? tail.after.first(where: isText)
        let isInsideLink = head.before.last?.hyperlink != nil && head.before.last?.hyperlink == tail.after.first?.hyperlink
        let hyperlink = removed.first(where: isText)?.hyperlink ?? (isInsideLink ? tail.after.first?.hyperlink : nil)
        func inlines(_ line: String) -> [Inline] {
            line.isEmpty ? [] : [Inline(.text(line), format: model?.format ?? RunFormat(), hyperlink: hyperlink)]
        }
        // Pictures, notes and markers take no room in the text, so they aren't what was deleted.
        let unseen = removed.filter { $0.plainText.isEmpty }

        var result: [Paragraph] = []
        for (index, line) in lines.enumerated() {
            let isFirst = index == 0, isLast = index == lines.count - 1
            var paragraph: Paragraph
            if isFirst {
                paragraph = replaced[0]
            } else if isLast, replaced.count > 1 {
                paragraph = replaced[replaced.count - 1]
            } else if index < replaced.count - 1 {
                paragraph = replaced[index]
            } else {
                paragraph = replaced[0].splitCopy()
            }
            paragraph.inlines = (isFirst ? head.before : []) + inlines(line) + (isFirst ? unseen : []) + (isLast ? tail.after : [])
            result.append(paragraph)
        }
        blocks.replaceSubrange(first.index...last.index, with: result.map { .paragraph($0) } + others)
        return true
    }

    private static func textLength(of blocks: [Block]) -> Int {
        let paragraphs = blocks.flatMap(\.paragraphs)
        return paragraphs.reduce(paragraphs.count - 1) { $0 + $1.plainText.unicodeScalars.count }
    }

    private static func split(_ inlines: [Inline], at offset: Int) -> (before: [Inline], after: [Inline]) {
        var before: [Inline] = []
        var remaining = offset
        for (index, inline) in inlines.enumerated() {
            let text = Array(inline.plainText.unicodeScalars)
            if remaining == 0, !text.isEmpty { return (before, Array(inlines[index...])) }
            if text.count <= remaining {
                before.append(inline)
                remaining -= text.count
                continue
            }
            var left = inline, right = inline
            left.displayRuns = nil
            right.displayRuns = nil
            left.content = .text(String(String.UnicodeScalarView(text[..<remaining])))
            right.content = .text(String(String.UnicodeScalarView(text[remaining...])))
            return (before + [left], [right] + inlines[(index + 1)...])
        }
        return (before, [])
    }

    public static func addRow(to table: inout Table) {
        let columns = max(1, table.columnCount)
        table.rows.append(TableRow(cells: (0..<columns).map { _ in TableCell(blocks: [.paragraph(Paragraph())]) }))
    }
}
