import Foundation

/// Markdown as HTML, for previewing a Markdown file as it reads: CommonMark's
/// blocks and inlines, with GitHub's tables, task lists, strikethrough and bare links.
public enum MarkdownHTML: Sendable {
    /// The HTML of the text's blocks, with no page around them.
    public static func body(from text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var html = ""
        if let frontMatter = frontMatterEnd(lines) {
            html += "<pre class=\"front-matter\"><code>" + escape(lines[1..<frontMatter].joined(separator: "\n")) + "</code></pre>\n"
            lines.removeFirst(frontMatter + 1)
        }
        var references: [String: Reference] = [:]
        var fence: (character: Character, length: Int)?
        lines = lines.filter { line in
            if let open = fence {
                if Markdown.closesFence(line, character: open.character, length: open.length) { fence = nil }
                return true
            }
            // A fence in a quote or a list item counts too.
            let content = line.drop { " \t>".contains($0) }.trimmingPrefix(#/(?:[-*+]|\d{1,9}[.)])[ \t]+/#)
            if let open = Renderer.fence(String(content)) {
                fence = (open.character, open.length)
                return true
            }
            guard let (label, reference) = referenceDefinition(line) else { return true }
            if references[label] == nil { references[label] = reference }
            return false
        }
        var renderer = Renderer(references: references)
        return html + renderer.blocks(lines, tight: false)
    }

    /// A whole page for a web view: the text's HTML, styled to read in light and dark.
    public static func page(from text: String, title: String = "") -> String {
        """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <title>\(escape(title))</title>
        <style>\(style)</style>
        </head><body><article class="markdown">
        \(body(from: text))
        </article></body></html>
        """
    }

    public static let style = """
    :root { color-scheme: light dark; --text: #1f2328; --muted: #59636e; --rule: #d1d9e0; --code: #f2f3f5; --link: #0a5bd3; --quote: #d1d9e0; }
    @media (prefers-color-scheme: dark) { :root { --text: #e6e7e9; --muted: #9aa3ad; --rule: #3a3f46; --code: #24272c; --link: #5ea2ff; --quote: #4a5058; } }
    html { -webkit-text-size-adjust: 100%; }
    body { margin: 0; background: Canvas; color: var(--text); font: 16px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
    .markdown { max-width: 860px; margin: 0 auto; padding: 24px 20px 48px; overflow-wrap: break-word; }
    .markdown > :first-child { margin-top: 0; }
    h1, h2, h3, h4, h5, h6 { margin: 1.4em 0 0.6em; line-height: 1.25; font-weight: 600; }
    h1 { font-size: 2em; padding-bottom: 0.3em; border-bottom: 1px solid var(--rule); }
    h2 { font-size: 1.5em; padding-bottom: 0.3em; border-bottom: 1px solid var(--rule); }
    h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: 0.875em; } h6 { font-size: 0.85em; color: var(--muted); }
    p, ul, ol, blockquote, pre, table { margin: 0 0 1em; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    ul, ol { padding-left: 2em; } li + li { margin-top: 0.25em; } li > ul, li > ol { margin: 0.25em 0 0; }
    li.task { list-style: none; } li.task > input { margin: 0 0.4em 0 -1.4em; vertical-align: middle; }
    blockquote { padding: 0 1em; color: var(--muted); border-left: 0.25em solid var(--quote); }
    code, pre { font: 0.875em/1.45 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    code { padding: 0.2em 0.4em; border-radius: 6px; background: var(--code); }
    pre { padding: 1em; overflow: auto; border-radius: 6px; background: var(--code); }
    pre code { padding: 0; background: none; font-size: 1em; }
    pre.front-matter { color: var(--muted); }
    hr { height: 0.25em; margin: 1.5em 0; border: 0; background: var(--rule); }
    table { display: block; width: max-content; max-width: 100%; overflow: auto; border-collapse: collapse; }
    th, td { padding: 6px 13px; border: 1px solid var(--rule); } th { font-weight: 600; }
    tr:nth-child(2n) td { background: color-mix(in srgb, var(--code) 60%, transparent); }
    img { max-width: 100%; }
    """

    public static func escape(_ text: some StringProtocol) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            default: result.append(character)
            }
        }
        return result
    }

    struct Reference {
        var url: String
        var title: String?
    }

    static func normalizedLabel(_ label: some StringProtocol) -> String {
        label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `---` on the first line, closed by `---` or `...` on a later one.
    private static func frontMatterEnd(_ lines: [String]) -> Int? {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        return lines.indices.dropFirst().first { ["---", "..."].contains(lines[$0].trimmingCharacters(in: .whitespaces)) }
    }

    /// `[label]: destination "title"`.
    private static func referenceDefinition(_ line: String) -> (String, Reference)? {
        guard Markdown.indentation(of: line) <= 3 else { return nil }
        let rest = line.drop { $0 == " " }
        guard rest.first == "[", !rest.hasPrefix("[^"), let close = rest.firstIndex(of: "]"),
              rest[rest.index(after: close)...].first == ":" else { return nil }
        let label = normalizedLabel(rest[rest.index(after: rest.startIndex)..<close])
        guard !label.isEmpty else { return nil }
        var remainder = rest[rest.index(close, offsetBy: 2)...].trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }
        var url: String
        if remainder.hasPrefix("<"), let end = remainder.firstIndex(of: ">") {
            url = String(remainder[remainder.index(after: remainder.startIndex)..<end])
            remainder = String(remainder[remainder.index(after: end)...]).trimmingCharacters(in: .whitespaces)
        } else {
            let end = remainder.firstIndex(where: \.isWhitespace) ?? remainder.endIndex
            url = String(remainder[..<end])
            remainder = String(remainder[end...]).trimmingCharacters(in: .whitespaces)
        }
        var title: String?
        if let open = remainder.first, let close = ["\"": "\"", "'": "'", "(": ")"][String(open)],
           remainder.count >= 2, remainder.hasSuffix(close) {
            title = String(remainder.dropFirst().dropLast())
        } else if !remainder.isEmpty {
            return nil
        }
        url = url.replacingOccurrences(of: " ", with: "%20")
        return (label, Reference(url: url, title: title))
    }
}

// MARK: - Blocks

private struct Renderer {
    let references: [String: MarkdownHTML.Reference]

    private enum ListMarker: Equatable {
        case bullet(Character)
        case ordered(Character)
    }

    private struct ItemStart {
        var marker: ListMarker
        var number: Int
        var indent: Int
        var contentOffset: Int
        var text: String
    }

    mutating func blocks(_ lines: [String], tight: Bool) -> String {
        var html = ""
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                index += 1
                continue
            }
            let indent = Markdown.indentation(of: line)
            let rest = String(line.drop { $0 == " " || $0 == "\t" })

            if indent >= 4 {
                var code: [String] = []
                while index < lines.count, isBlank(lines[index]) || Markdown.indentation(of: lines[index]) >= 4 {
                    code.append(stripColumns(lines[index], 4))
                    index += 1
                }
                while code.last.map(isBlank) == true { code.removeLast() }
                html += "<pre><code>" + MarkdownHTML.escape(code.joined(separator: "\n")) + "</code></pre>\n"
                continue
            }
            if let fence = Self.fence(rest) {
                var code: [String] = []
                index += 1
                while index < lines.count {
                    if Markdown.indentation(of: lines[index]) <= 3,
                       Markdown.closesFence(lines[index], character: fence.character, length: fence.length) {
                        index += 1
                        break
                    }
                    code.append(stripColumns(lines[index], indent))
                    index += 1
                }
                let language = fence.info.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                let attribute = language.isEmpty ? "" : " class=\"language-\(MarkdownHTML.escape(language))\""
                html += "<pre><code\(attribute)>" + MarkdownHTML.escape(code.joined(separator: "\n"))
                    + (code.isEmpty ? "" : "\n") + "</code></pre>\n"
                continue
            }
            if let (level, text) = atxHeading(rest) {
                html += "<h\(level)>" + inline(text) + "</h\(level)>\n"
                index += 1
                continue
            }
            if isThematicBreak(rest) {
                html += "<hr>\n"
                index += 1
                continue
            }
            if rest.hasPrefix(">") {
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index]
                    let currentRest = current.drop { $0 == " " || $0 == "\t" }
                    if Markdown.indentation(of: current) <= 3, currentRest.hasPrefix(">") {
                        var inner = currentRest.dropFirst()
                        if inner.first == " " { inner = inner.dropFirst() }
                        quoted.append(String(inner))
                    } else if !isBlank(current), let last = quoted.last, !isBlank(last), !startsBlock(current) {
                        quoted.append(current)
                    } else {
                        break
                    }
                    index += 1
                }
                html += "<blockquote>\n" + blocks(quoted, tight: false) + "</blockquote>\n"
                continue
            }
            if isHTMLBlock(rest) {
                var raw: [String] = []
                while index < lines.count, !isBlank(lines[index]) {
                    raw.append(lines[index])
                    index += 1
                }
                html += raw.joined(separator: "\n") + "\n"
                continue
            }
            if index + 1 < lines.count, let table = table(lines, at: index) {
                html += table.html
                index = table.end
                continue
            }
            if let item = itemStart(line) {
                let list = self.list(lines, at: index, first: item)
                html += list.html
                index = list.end
                continue
            }

            var paragraph: [String] = []
            var heading: Int?
            while index < lines.count {
                let current = lines[index]
                if isBlank(current) { break }
                if !paragraph.isEmpty, Markdown.indentation(of: current) <= 3 {
                    let trimmed = current.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty, trimmed.allSatisfy({ $0 == "=" }) {
                        heading = 1
                        index += 1
                        break
                    }
                    if !trimmed.isEmpty, trimmed.allSatisfy({ $0 == "-" }) {
                        heading = 2
                        index += 1
                        break
                    }
                }
                if !paragraph.isEmpty, startsBlock(current, interruptingParagraph: true) { break }
                paragraph.append(current)
                index += 1
            }
            let content = inline(paragraphText(paragraph))
            if let heading {
                html += "<h\(heading)>" + content + "</h\(heading)>\n"
            } else {
                html += tight ? content + "\n" : "<p>" + content + "</p>\n"
            }
        }
        return html
    }

    /// The paragraph's lines, each without the space around it, but keeping
    /// the two spaces or backslash that break a line.
    private func paragraphText(_ lines: [String]) -> String {
        lines.enumerated().map { offset, line in
            var text = String(line.drop { $0 == " " || $0 == "\t" })
            if offset < lines.count - 1, text.hasSuffix("  ") {
                text = text.trimmingCharacters(in: .whitespaces) + "  "
            } else {
                text = text.trimmingCharacters(in: .whitespaces)
            }
            return text
        }.joined(separator: "\n")
    }

    private func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// The line without its first `columns` columns of indentation.
    private func stripColumns(_ line: String, _ columns: Int) -> String {
        var column = 0
        var index = line.startIndex
        while index < line.endIndex, column < columns {
            switch line[index] {
            case " ": column += 1
            case "\t": column += 4 - column % 4
            default: return String(line[index...])
            }
            index = line.index(after: index)
        }
        return (column > columns ? String(repeating: " ", count: column - columns) : "") + String(line[index...])
    }

    static func fence(_ rest: String) -> (character: Character, length: Int, info: String)? {
        guard let first = rest.first, first == "`" || first == "~" else { return nil }
        let length = rest.prefix { $0 == first }.count
        guard length >= 3 else { return nil }
        let info = rest.dropFirst(length).trimmingCharacters(in: .whitespaces)
        if first == "`", info.contains("`") { return nil }
        return (first, length, info)
    }

    private func atxHeading(_ rest: String) -> (Int, String)? {
        guard case .heading(let level, let text)? = Markdown.lineStart(rest) else { return nil }
        return (level, text)
    }

    private func isThematicBreak(_ rest: String) -> Bool {
        guard let first = rest.first, "-*_".contains(first) else { return false }
        let marks = rest.filter { $0 != " " && $0 != "\t" }
        return marks.count >= 3 && marks.allSatisfy { $0 == first }
    }

    private static let blockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center", "col",
        "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer",
        "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe",
        "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p",
        "param", "pre", "script", "search", "section", "style", "summary", "table", "tbody", "td", "textarea",
        "tfoot", "th", "thead", "title", "tr", "track", "ul",
    ]

    /// Block-level tags start HTML of their own; any other tag does only
    /// alone on its line, and then not in the middle of a paragraph.
    private func isHTMLBlock(_ rest: String, interruptingParagraph: Bool = false) -> Bool {
        guard rest.hasPrefix("<") else { return false }
        if rest.hasPrefix("<!--") || rest.hasPrefix("<?") || rest.hasPrefix("<!") { return true }
        let name = rest.dropFirst().drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
        guard !name.isEmpty, name.first?.isLetter == true else { return false }
        if Self.blockTags.contains(name) { return true }
        guard !interruptingParagraph else { return false }
        return Self.isLoneTag(rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isLoneTag(_ line: String) -> Bool {
        line.range(of: #"^</?[A-Za-z][A-Za-z0-9-]*(\s+[A-Za-z_:][A-Za-z0-9_.:-]*(\s*=\s*("[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*\s*/?>$"#,
                   options: .regularExpression) != nil
    }

    /// Whether a line starts a block of its own, ending a quote's lazy lines or,
    /// with `interruptingParagraph`, a paragraph.
    private func startsBlock(_ line: String, interruptingParagraph: Bool = false) -> Bool {
        guard Markdown.indentation(of: line) <= 3 else { return false }
        let rest = String(line.drop { $0 == " " || $0 == "\t" })
        if Self.fence(rest) != nil || atxHeading(rest) != nil || isThematicBreak(rest) || rest.hasPrefix(">") { return true }
        if isHTMLBlock(rest, interruptingParagraph: interruptingParagraph) { return true }
        if let item = itemStart(line) {
            // An ordered list must start at one to break into a paragraph.
            guard interruptingParagraph else { return true }
            if case .ordered = item.marker { return item.number == 1 && !item.text.isEmpty }
            return !item.text.isEmpty
        }
        return false
    }

    // MARK: Lists

    private func itemStart(_ line: String) -> ItemStart? {
        let indent = Markdown.indentation(of: line)
        let rest = Array(line.drop { $0 == " " || $0 == "\t" })
        guard let first = rest.first, !isThematicBreak(String(rest)) else { return nil }
        let markerLength: Int
        let marker: ListMarker
        var number = 1
        if "-+*".contains(first) {
            markerLength = 1
            marker = .bullet(first)
        } else {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }.count
            guard (1...9).contains(digits), digits < rest.count, ".)".contains(rest[digits]) else { return nil }
            markerLength = digits + 1
            marker = .ordered(rest[digits])
            number = Int(String(rest[..<digits])) ?? 1
        }
        guard markerLength == rest.count || rest[markerLength] == " " || rest[markerLength] == "\t" else { return nil }
        let after = rest[markerLength...]
        let gap = after.prefix { $0 == " " || $0 == "\t" }.count
        let text = String(after.dropFirst(gap))
        // Five or more spaces after the marker start indented code, which counts from one space on.
        let spacing = text.isEmpty ? 1 : (gap >= 5 ? 1 : gap)
        return ItemStart(marker: marker, number: number, indent: indent, contentOffset: indent + markerLength + spacing,
                         text: gap >= 5 ? String(repeating: " ", count: gap - 1) + text : text)
    }

    private mutating func list(_ lines: [String], at start: Int, first: ItemStart) -> (html: String, end: Int) {
        var items: [[String]] = []
        var index = start
        var loose = false
        var current = first
        while true {
            var item = [current.text]
            index += 1
            var blankRun = 0
            while index < lines.count {
                let line = lines[index]
                if isBlank(line) {
                    blankRun += 1
                    item.append("")
                    index += 1
                    continue
                }
                let indent = Markdown.indentation(of: line)
                if indent >= current.contentOffset {
                    item.append(stripColumns(line, current.contentOffset))
                    blankRun = 0
                    index += 1
                    continue
                }
                if blankRun == 0, !startsBlock(line), item.last.map(isBlank) == false {
                    // A lazy line continues the item's paragraph.
                    item.append(line)
                    index += 1
                    continue
                }
                break
            }
            // Blank lines at an item's end belong between items, which makes the list loose if another follows.
            var trailing = 0
            while item.count > 1, item.last.map(isBlank) == true {
                item.removeLast()
                trailing += 1
            }
            if hasInnerBlank(item) { loose = true }
            items.append(item)
            guard index < lines.count, let next = itemStart(lines[index]), next.marker == current.marker,
                  next.indent < current.contentOffset else {
                index -= trailing
                break
            }
            if trailing > 0 { loose = true }
            current = next
        }

        var html = ""
        let tag: String
        if case .ordered = first.marker {
            tag = "ol"
            html += first.number == 1 ? "<ol>\n" : "<ol start=\"\(first.number)\">\n"
        } else {
            tag = "ul"
            html += "<ul>\n"
        }
        for var item in items {
            var opening = "<li>"
            if let head = item.first, head.count >= 3, head.hasPrefix("["),
               let state = ["[ ]": false, "[x]": true, "[X]": true][String(head.prefix(3))],
               head.count == 3 || head.dropFirst(3).first == " " {
                opening = "<li class=\"task\"><input type=\"checkbox\" disabled\(state ? " checked" : "")> "
                item[0] = String(head.dropFirst(3).drop { $0 == " " })
            }
            var content = blocks(item, tight: !loose)
            if content.hasSuffix("\n") { content.removeLast() }
            html += opening + content + "</li>\n"
        }
        return (html + "</\(tag)>\n", index)
    }

    /// Whether a blank line parts two of the item's own blocks, outside code and nested lists.
    private func hasInnerBlank(_ item: [String]) -> Bool {
        var inFence = false
        for (offset, line) in item.enumerated() {
            if Self.fence(String(line.drop { $0 == " " })) != nil {
                inFence.toggle()
                continue
            }
            guard !inFence, isBlank(line), offset > 0, offset + 1 < item.count else { continue }
            let next = item[offset + 1]
            if !isBlank(next), Markdown.indentation(of: next) == 0, itemStart(next) == nil { return true }
        }
        return false
    }

    // MARK: Tables

    private func cells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
        var cells: [String] = []
        var cell = ""
        var escaped = false
        var inCode = false
        for character in text {
            if escaped {
                if character != "|" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "`" {
                inCode.toggle()
                cell.append(character)
            } else if character == "|", !inCode {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private mutating func table(_ lines: [String], at index: Int) -> (html: String, end: Int)? {
        let header = lines[index]
        guard header.contains("|"), Markdown.indentation(of: header) <= 3 else { return nil }
        let delimiter = lines[index + 1].trimmingCharacters(in: .whitespaces)
        guard delimiter.contains("-"), delimiter.allSatisfy({ "|:- \t".contains($0) }) else { return nil }
        let alignments: [String?] = cells(delimiter).map { cell in
            guard !cell.isEmpty, cell.allSatisfy({ ":-".contains($0) }), cell.contains("-") else { return "invalid" }
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): return "center"
            case (true, false): return "left"
            case (false, true): return "right"
            default: return nil
            }
        }
        let headings = cells(header)
        guard !alignments.contains("invalid"), headings.count == alignments.count else { return nil }

        func row(_ values: [String], cell: String) -> String {
            var html = "<tr>"
            for (column, alignment) in alignments.enumerated() {
                let value = column < values.count ? values[column] : ""
                let attribute = alignment.map { " style=\"text-align: \($0)\"" } ?? ""
                html += "<\(cell)\(attribute)>" + inline(value) + "</\(cell)>"
            }
            return html + "</tr>\n"
        }
        var html = "<table>\n<thead>\n" + row(headings, cell: "th") + "</thead>\n"
        var end = index + 2
        var body = ""
        while end < lines.count, !isBlank(lines[end]), lines[end].contains("|") || !startsBlock(lines[end]) {
            if startsBlock(lines[end]) { break }
            body += row(cells(lines[end]), cell: "td")
            end += 1
        }
        if !body.isEmpty { html += "<tbody>\n" + body + "</tbody>\n" }
        return (html + "</table>\n", end)
    }

    // MARK: - Inlines

    private struct Piece {
        var html: String
        var delimiter: Delimiter?
        var opens: [String] = []
        var closes: [String] = []
    }

    private struct Delimiter {
        var character: Character
        var count: Int
        let length: Int
        var canOpen: Bool
        var canClose: Bool
    }

    func inline(_ text: String, insideLink: Bool = false) -> String {
        let characters = Array(text)
        var pieces: [Piece] = []
        var literal = ""
        func flush() {
            if !literal.isEmpty { pieces.append(Piece(html: MarkdownHTML.escape(literal))) }
            literal = ""
        }
        func raw(_ html: String) {
            flush()
            pieces.append(Piece(html: html))
        }

        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "\\", next == "\n" {
                raw("<br>\n")
                index += 2
            } else if character == "\\", let next, next.isASCIIPunctuation {
                literal.append(next)
                index += 2
            } else if character == "\n" {
                if literal.hasSuffix("  ") {
                    literal = String(literal.dropLast(literal.reversed().prefix { $0 == " " }.count))
                    raw("<br>\n")
                } else {
                    while literal.hasSuffix(" ") { literal.removeLast() }
                    literal.append("\n")
                }
                index += 1
            } else if character == "`" {
                let run = runLength(characters, index)
                if let close = closingBackticks(characters, from: index + run, length: run) {
                    var code = String(characters[(index + run)..<close]).replacingOccurrences(of: "\n", with: " ")
                    if code.count >= 2, code.first == " ", code.last == " ", !code.allSatisfy({ $0 == " " }) {
                        code = String(code.dropFirst().dropLast())
                    }
                    raw("<code>" + MarkdownHTML.escape(code) + "</code>")
                    index = close + run
                } else {
                    literal += String(repeating: "`", count: run)
                    index += run
                }
            } else if character == "!", next == "[", let link = link(characters, at: index + 1) {
                let title = link.title.map { " title=\"\(MarkdownHTML.escape($0))\"" } ?? ""
                raw("<img src=\"\(MarkdownHTML.escape(link.url))\" alt=\"\(MarkdownHTML.escape(plain(link.text)))\"\(title)>")
                index = link.end
            } else if character == "[", let link = link(characters, at: index) {
                let title = link.title.map { " title=\"\(MarkdownHTML.escape($0))\"" } ?? ""
                raw("<a href=\"\(MarkdownHTML.escape(link.url))\"\(title)>" + inline(String(link.text), insideLink: true) + "</a>")
                index = link.end
            } else if character == "<", let (html, end) = angle(characters, at: index) {
                raw(html)
                index = end
            } else if character == "&", let end = entityEnd(characters, at: index) {
                raw(String(characters[index..<end]))
                index = end
            } else if !insideLink, (character == "h" || character == "w"), let (html, end) = bareLink(characters, at: index) {
                raw(html)
                index = end
            } else if "*_~".contains(character) {
                let run = runLength(characters, index)
                guard character != "~" || run <= 2 else {
                    literal += String(repeating: character, count: run)
                    index += run
                    continue
                }
                let before = index > 0 ? characters[index - 1] : " "
                let after = index + run < characters.count ? characters[index + run] : " "
                let punctuation = { (c: Character) in c.isPunctuation || c.isSymbol }
                let leftFlanking = !after.isWhitespace && (!punctuation(after) || before.isWhitespace || punctuation(before))
                let rightFlanking = !before.isWhitespace && (!punctuation(before) || after.isWhitespace || punctuation(after))
                let isUnderscore = character == "_"
                flush()
                pieces.append(Piece(html: "", delimiter: Delimiter(
                    character: character, count: run, length: run,
                    canOpen: leftFlanking && (!isUnderscore || !rightFlanking || punctuation(before)),
                    canClose: rightFlanking && (!isUnderscore || !leftFlanking || punctuation(after))
                )))
                index += run
            } else {
                literal.append(character)
                index += 1
            }
        }
        flush()
        resolveEmphasis(&pieces)
        return pieces.map { piece in
            let remaining = piece.delimiter.map { String(repeating: $0.character, count: $0.count) } ?? ""
            return piece.closes.joined() + remaining + piece.opens.joined() + piece.html
        }.joined()
    }

    private func resolveEmphasis(_ pieces: inout [Piece]) {
        var closer = 0
        while closer < pieces.count {
            guard let closing = pieces[closer].delimiter, closing.canClose, closing.count > 0 else {
                closer += 1
                continue
            }
            let opener = pieces[..<closer].lastIndex { piece in
                guard let opening = piece.delimiter, opening.canOpen, opening.count > 0,
                      opening.character == closing.character else { return false }
                if closing.character == "~" { return opening.count == closing.count }
                let mixed = opening.canClose || closing.canOpen
                let sum = opening.length + closing.length
                return !(mixed && sum % 3 == 0 && !(opening.length % 3 == 0 && closing.length % 3 == 0))
            }
            guard let opener else {
                if !closing.canOpen { pieces[closer].delimiter?.canClose = false }
                closer += 1
                continue
            }
            let used = closing.character == "~" ? closing.count : min(closing.count, pieces[opener].delimiter!.count) >= 2 ? 2 : 1
            let tag = closing.character == "~" ? "del" : used == 2 ? "strong" : "em"
            pieces[opener].delimiter!.count -= used
            pieces[closer].delimiter!.count -= used
            pieces[opener].opens.insert("<\(tag)>", at: 0)
            pieces[closer].closes.append("</\(tag)>")
            for inner in (opener + 1)..<closer {
                pieces[inner].delimiter?.canOpen = false
                pieces[inner].delimiter?.canClose = false
            }
            if pieces[closer].delimiter!.count == 0 { closer += 1 }
        }
    }

    private func runLength(_ characters: [Character], _ index: Int) -> Int {
        characters[index...].prefix { $0 == characters[index] }.count
    }

    private func closingBackticks(_ characters: [Character], from start: Int, length: Int) -> Int? {
        var index = start
        while index < characters.count {
            guard characters[index] == "`" else {
                index += 1
                continue
            }
            let run = runLength(characters, index)
            if run == length { return index }
            index += run
        }
        return nil
    }

    /// The text of a picture's description, without its formatting.
    private func plain(_ characters: ArraySlice<Character>) -> String {
        String(characters.filter { !"*_`~[]".contains($0) })
    }

    /// `[text](destination "title")`, `[text][label]`, `[text][]` or `[text]`, from its `[`.
    private func link(_ characters: [Character], at start: Int) -> (text: ArraySlice<Character>, url: String, title: String?, end: Int)? {
        var depth = 0
        var index = start
        var close: Int?
        while index < characters.count, close == nil {
            switch characters[index] {
            case "\\": index += 1
            case "`":
                let run = runLength(characters, index)
                if let end = closingBackticks(characters, from: index + run, length: run) { index = end + run - 1 }
            case "[": depth += 1
            case "]":
                depth -= 1
                if depth == 0 { close = index }
            default: break
            }
            index += 1
        }
        guard let close else { return nil }
        let text = characters[(start + 1)..<close]
        if close + 1 < characters.count, characters[close + 1] == "(", let target = destination(characters, from: close + 2) {
            return (text, target.url, target.title, target.end)
        }
        if close + 1 < characters.count, characters[close + 1] == "[",
           let labelEnd = characters[(close + 2)...].firstIndex(of: "]") {
            let label = String(characters[(close + 2)..<labelEnd])
            let key = MarkdownHTML.normalizedLabel(label.isEmpty ? String(text) : label)
            if let reference = references[key] { return (text, reference.url, reference.title, labelEnd + 1) }
            return nil
        }
        if let reference = references[MarkdownHTML.normalizedLabel(String(text))] {
            return (text, reference.url, reference.title, close + 1)
        }
        return nil
    }

    /// What follows a link's `(`: its destination, its title if it has one, and the index after its `)`.
    private func destination(_ characters: [Character], from start: Int) -> (url: String, title: String?, end: Int)? {
        var index = start
        func skipSpace() { while index < characters.count, characters[index] == " " || characters[index] == "\n" { index += 1 } }
        skipSpace()
        var url = ""
        if index < characters.count, characters[index] == "<" {
            index += 1
            while index < characters.count, characters[index] != ">" {
                if characters[index] == "\n" { return nil }
                url.append(characters[index])
                index += 1
            }
            guard index < characters.count else { return nil }
            index += 1
        } else {
            var parentheses = 0
            while index < characters.count {
                let character = characters[index]
                if character == " " || character == "\n" { break }
                if character == "\\", index + 1 < characters.count, characters[index + 1].isASCIIPunctuation {
                    url.append(characters[index + 1])
                    index += 2
                    continue
                }
                if character == "(" { parentheses += 1 }
                if character == ")" {
                    if parentheses == 0 { break }
                    parentheses -= 1
                }
                url.append(character)
                index += 1
            }
        }
        skipSpace()
        var title: String?
        if index < characters.count, let closing = ["\"": "\"", "'": "'", "(": ")"][String(characters[index])] {
            let close = Character(closing)
            index += 1
            var value = ""
            while index < characters.count, characters[index] != close {
                if characters[index] == "\\", index + 1 < characters.count {
                    index += 1
                }
                value.append(characters[index])
                index += 1
            }
            guard index < characters.count else { return nil }
            index += 1
            title = value
            skipSpace()
        }
        guard index < characters.count, characters[index] == ")" else { return nil }
        return (url.replacingOccurrences(of: " ", with: "%20"), title, index + 1)
    }

    /// An autolink, `<https://…>` or `<name@host>`, or a tag of HTML, from its `<`.
    private func angle(_ characters: [Character], at start: Int) -> (String, Int)? {
        guard let close = characters[(start + 1)...].firstIndex(where: { $0 == ">" || $0 == "<" || $0 == "\n" }),
              characters[close] == ">" else {
            return htmlComment(characters, at: start)
        }
        let inside = String(characters[(start + 1)..<close])
        if let scheme = inside.firstIndex(of: ":"), inside[..<scheme].count >= 2,
           inside[..<scheme].allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }),
           !inside.contains(where: \.isWhitespace) {
            return ("<a href=\"\(MarkdownHTML.escape(inside))\">" + MarkdownHTML.escape(inside) + "</a>", close + 1)
        }
        if inside.contains("@"), !inside.contains(where: \.isWhitespace), !inside.contains("/") {
            return ("<a href=\"mailto:\(MarkdownHTML.escape(inside))\">" + MarkdownHTML.escape(inside) + "</a>", close + 1)
        }
        if let first = inside.first, first.isLetter || first == "/" && inside.dropFirst().first?.isLetter == true {
            return ("<" + inside + ">", close + 1)
        }
        return htmlComment(characters, at: start)
    }

    private func htmlComment(_ characters: [Character], at start: Int) -> (String, Int)? {
        guard characters[start...].starts(with: Array("<!--")) else { return nil }
        var index = start + 4
        while index + 2 < characters.count {
            if characters[index] == "-", characters[index + 1] == "-", characters[index + 2] == ">" {
                return (String(characters[start...(index + 2)]), index + 3)
            }
            index += 1
        }
        return nil
    }

    private func entityEnd(_ characters: [Character], at start: Int) -> Int? {
        var index = start + 1
        if index < characters.count, characters[index] == "#" { index += 1 }
        let nameStart = index
        while index < characters.count, index - nameStart < 32, characters[index].isASCII,
              characters[index].isLetter || characters[index].isNumber {
            index += 1
        }
        guard index > nameStart, index < characters.count, characters[index] == ";" else { return nil }
        return index + 1
    }

    /// GitHub's bare links: `https://…`, `http://…` and `www.…`, not inside a word.
    private func bareLink(_ characters: [Character], at start: Int) -> (String, Int)? {
        if start > 0, characters[start - 1].isLetter || characters[start - 1].isNumber { return nil }
        let rest = characters[start...]
        let prefix: String
        if rest.starts(with: Array("https://")) { prefix = "" }
        else if rest.starts(with: Array("http://")) { prefix = "" }
        else if rest.starts(with: Array("www.")) { prefix = "http://" }
        else { return nil }
        var end = start
        while end < characters.count, !characters[end].isWhitespace, characters[end] != "<" { end += 1 }
        // Punctuation that ends a sentence is not part of the link, nor an unmatched closing parenthesis.
        while end > start, "?!.,:*_~'\"".contains(characters[end - 1]) { end -= 1 }
        if end > start, characters[end - 1] == ")" {
            let text = characters[start..<end]
            if text.filter({ $0 == ")" }).count > text.filter({ $0 == "(" }).count { end -= 1 }
        }
        let url = String(characters[start..<end])
        guard url.count > (prefix.isEmpty ? 8 : 4) else { return nil }
        return ("<a href=\"\(MarkdownHTML.escape(prefix + url))\">" + MarkdownHTML.escape(url) + "</a>", end)
    }
}

// MARK: - Source and rich text

/// A Markdown file opens as its source, in the code editor, and can be
/// edited as rich text for a while: these turn one into the other.
public enum MarkdownEditing: Sendable {
    /// The source rich text was made from, kept so that rich text left as it
    /// was goes back to exactly that source rather than to Markdown written anew.
    public struct Kept: Equatable, Sendable {
        public let source: WordDocument
        let written: String
    }

    /// The rich text a Markdown source reads as, keeping how its file is written.
    public static func richText(from source: WordDocument) -> (document: WordDocument, kept: Kept) {
        var rich = MarkdownReader.document(from: PlainText.text(of: source))
        rich.textEncoding = source.textEncoding
        rich.lineEnding = source.lineEnding
        return (rich, Kept(source: source, written: markdown(of: rich)))
    }

    /// Rich text written back as Markdown source: the source it came from if it is unchanged.
    public static func source(from rich: WordDocument, kept: Kept? = nil) -> WordDocument {
        let written = markdown(of: rich)
        if let kept, kept.written == written { return kept.source }
        return source(text: written, like: rich)
    }

    /// `text` as Markdown source, written as `file` is.
    public static func source(text: String, like file: WordDocument) -> WordDocument {
        var source = WordDocument()
        source.body = PlainText.body(from: text, format: PlainText.codeFormat)
        source.sourceLanguage = .markdown
        source.textEncoding = file.textEncoding
        source.lineEnding = file.lineEnding
        return source
    }

    /// Whether rich text is still as it was made from its source.
    public static func isUnchanged(_ rich: WordDocument, kept: Kept) -> Bool {
        markdown(of: rich) == kept.written
    }

    private static func markdown(of rich: WordDocument) -> String {
        var text = rich
        text.body = Revisions.resolve(rich.body, accept: true)
        var markdown = MarkdownWriter.string(from: text)
        if markdown.hasSuffix("\n") { markdown.removeLast() }
        return markdown
    }
}

extension WordDocument {
    /// Markdown source as the rich text it reads as, for saving in a format
    /// that keeps formatting; any other document as it is.
    public var readingMarkdown: WordDocument {
        sourceLanguage == .markdown ? MarkdownEditing.richText(from: self).document : self
    }
}
