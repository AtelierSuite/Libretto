import Foundation
import LibrettoEngine

/// What Siri and Shortcuts read from and do to a document, apart from the
/// file it is kept in. Rich text is read and written as Markdown; source
/// code, plain text and Markdown files as their own lines.
enum DocumentAutomation {
    enum Failure: Error, LocalizedError, Equatable {
        case noSection(String)
        case notFound(String)
        case nothingToAdd

        var errorDescription: String? {
            switch self {
            case .noSection(let heading):
                return String(format: String(localized: "Automation.Error.NoSection", table: "Intents"), heading)
            case .notFound(let text):
                return String(format: String(localized: "Automation.Error.NotFound", table: "Intents"), text)
            case .nothingToAdd:
                return String(localized: "Automation.Error.NothingToAdd", table: "Intents")
            }
        }
    }

    struct Heading: Equatable {
        var level: Int
        var text: String
        var block: Int
    }

    /// The document as it reads, with tracked changes accepted.
    static func text(of document: WordDocument) -> String {
        var reading = document
        reading.body = Revisions.resolve(document.body, accept: true)
        if reading.sourceLanguage != nil { return PlainText.text(of: reading) }
        return MarkdownWriter.string(from: reading).trimmingCharacters(in: .newlines)
    }

    /// The text of the blocks in `range`, read the way `text(of:)` reads the whole.
    static func text(of document: WordDocument, blocks range: Range<Int>) -> String {
        var part = document
        part.body = Array(document.body[range])
        return text(of: part)
    }

    /// The headings, in order: styled headings and titles in rich text, `#` lines in Markdown.
    static func headings(in document: WordDocument) -> [Heading] {
        document.body.indices.compactMap { index in
            guard case .paragraph(let paragraph) = document.body[index],
                  let level = headingLevel(of: paragraph, in: document) else { return nil }
            let text = headingText(of: paragraph, in: document)
            return text.isEmpty ? nil : Heading(level: level, text: text, block: index)
        }
    }

    /// The outline as Markdown headings, one a line.
    static func outline(of document: WordDocument) -> [String] {
        headings(in: document).map { String(repeating: "#", count: min($0.level, 6)) + " " + $0.text }
    }

    private static func headingLevel(of paragraph: Paragraph, in document: WordDocument) -> Int? {
        switch document.sourceLanguage {
        case .markdown:
            let hashes = paragraph.plainText.prefix { $0 == "#" }.count
            guard (1...6).contains(hashes) else { return nil }
            let rest = paragraph.plainText.dropFirst(hashes)
            return rest.isEmpty || rest.first == " " ? hashes : nil
        case nil:
            if paragraph.properties.styleID == ParagraphStyleChoice.title.defaultID { return 1 }
            return document.styles.headingLevel(ofStyle: paragraph.properties.styleID)
        default:
            return nil
        }
    }

    private static func headingText(of paragraph: Paragraph, in document: WordDocument) -> String {
        var text = paragraph.plainText
        if document.sourceLanguage == .markdown {
            text = String(text.drop { $0 == "#" })
            while text.hasSuffix("#") { text.removeLast() }
        }
        return text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The heading a name means: one that reads the same, ignoring case and
    /// width, or else the only one that starts with or contains it.
    static func heading(named name: String, in document: WordDocument) -> Heading? {
        let wanted = normalized(name.drop { $0 == "#" })
        guard !wanted.isEmpty else { return nil }
        let all = headings(in: document)
        if let exact = all.first(where: { normalized($0.text) == wanted }) { return exact }
        for test in [{ (text: String) in text.hasPrefix(wanted) }, { $0.contains(wanted) }] {
            let matches = all.filter { test(normalized($0.text)) }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    /// The blocks a heading's section covers: from the heading up to the next
    /// heading at its level or above.
    static func section(_ heading: Heading, in document: WordDocument) -> Range<Int> {
        let end = headings(in: document).first { $0.block > heading.block && $0.level <= heading.level }?.block
        return heading.block..<(end ?? document.body.count)
    }

    static func section(named name: String, in document: WordDocument) throws -> Range<Int> {
        guard let heading = heading(named: name, in: document) else { throw Failure.noSection(name) }
        return section(heading, in: document)
    }

    private static func normalized(_ text: some StringProtocol) -> String {
        String(text).folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    // MARK: - Finding

    /// Each paragraph, table row or line holding `query`, after the heading it is under.
    static func find(_ query: String, in document: WordDocument, limit: Int = 50) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        let body = Revisions.resolve(document.body, accept: true)
        let headingAt = Dictionary(headings(in: document).map { ($0.block, $0.text) }) { first, _ in first }
        var current: String?
        var found: [String] = []
        for (index, block) in body.enumerated() {
            if let heading = headingAt[index] { current = heading }
            let texts: [String]
            switch block {
            case .paragraph(let paragraph): texts = [paragraph.plainText]
            case .table(let table):
                texts = table.rows.map { row in
                    row.cells.map { $0.plainText.replacingOccurrences(of: "\n", with: " ") }.joined(separator: " | ")
                }
            case .preserved(let preserved): texts = [preserved.displayText]
            }
            for text in texts where text.range(of: needle, options: options) != nil {
                let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let current, headingAt[index] == nil {
                    found.append(current + " › " + line)
                } else {
                    found.append(line)
                }
                if found.count == limit { return found }
            }
        }
        return found
    }

    // MARK: - Adding

    /// Puts `markdown` at the end of the document, or of a heading's section.
    static func append(_ markdown: String, to document: inout WordDocument, inSection name: String? = nil) throws {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.nothingToAdd }
        var position = document.body.count
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            position = try section(named: name, in: document).upperBound
        }
        // A section ends with the blank lines before the next heading; what is added goes above them.
        if document.sourceLanguage != nil {
            while position > 0, isBlank(document.body[position - 1]), position < document.body.count { position -= 1 }
        }
        var blocks = self.blocks(from: trimmed, for: &document)
        if document.sourceLanguage == .markdown {
            let continuesList = position > 0 && isListItem(document.body[position - 1]) && blocks.first.map(isListItem) == true
            if position > 0, !isBlank(document.body[position - 1]), !continuesList { blocks.insert(blankLine, at: 0) }
            if position < document.body.count, !isBlank(document.body[position]) { blocks.append(blankLine) }
        }
        if document.sourceLanguage == nil, document.body.count == 1, isBlank(document.body[0]) {
            // A new document's one empty paragraph gives way to what is added.
            document.body = blocks
        } else {
            document.body.insert(contentsOf: blocks, at: position)
        }
    }

    /// Replaces a heading's section, keeping the heading, or with no heading
    /// the whole document, with `markdown`.
    static func rewrite(_ markdown: String, in document: inout WordDocument, section name: String? = nil) throws {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.nothingToAdd }
        var blocks = self.blocks(from: trimmed, for: &document)
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            document.body = blocks
            return
        }
        let range = try section(named: name, in: document)
        let start = range.lowerBound + 1
        if document.sourceLanguage == .markdown {
            blocks.insert(blankLine, at: 0)
            if range.upperBound < document.body.count { blocks.append(blankLine) }
        }
        document.body.replaceSubrange(start..<range.upperBound, with: blocks)
    }

    /// The words of a section, or the whole document, that a rewrite would replace.
    static func wordCount(of document: WordDocument, section name: String?) throws -> Int {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return document.wordCount }
        let range = try section(named: name, in: document)
        var part = document
        part.body = Array(document.body[(range.lowerBound + 1)..<range.upperBound])
        return part.wordCount
    }

    /// Whether a Markdown line is a list item, which more items follow without a blank line.
    private static func isListItem(_ block: Block) -> Bool {
        guard case .paragraph(let paragraph) = block else { return false }
        let line = paragraph.plainText.drop { $0 == " " }
        if ["- ", "* ", "+ "].contains(where: line.hasPrefix) { return true }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        return !digits.isEmpty && [". ", ") "].contains(where: line.dropFirst(digits.count).hasPrefix)
    }

    private static var blankLine: Block {
        .paragraph(Paragraph(inlines: [], properties: ParagraphProperties(spacingAfter: 0)))
    }

    private static func isBlank(_ block: Block) -> Bool {
        guard case .paragraph(let paragraph) = block else { return false }
        return paragraph.plainText.trimmingCharacters(in: .whitespaces).isEmpty
            && !paragraph.inlines.contains { if case .image = $0.content { return true } else { return false } }
    }

    /// Markdown as the document's own blocks: lines for a text file, and for
    /// rich text, paragraphs in the document's own heading, quote and list styles.
    private static func blocks(from markdown: String, for document: inout WordDocument) -> [Block] {
        if document.sourceLanguage != nil {
            return PlainText.body(from: markdown, format: PlainText.codeFormat)
        }
        let source = MarkdownReader.document(from: markdown)
        var lists: [Int: Int] = [:]
        return source.body.map { block in
            guard case .paragraph(var paragraph) = block else { return block }
            if let id = paragraph.properties.styleID,
               let choice = ParagraphStyleChoice.allCases.first(where: { $0.defaultID == id }) {
                paragraph.properties.styleID = document.styles.ensureStyle(choice)
            }
            if let list = paragraph.properties.list {
                let kind = source.numbering.kind(of: list.numberingID) ?? .bulleted
                let id = lists[list.numberingID] ?? document.numbering.addList(kind)
                lists[list.numberingID] = id
                paragraph.properties.list = ListReference(numberingID: id, level: list.level)
            }
            return .paragraph(paragraph)
        }
    }

    // MARK: - Replacing

    /// How many times `text` appears, as `replace` would find it.
    static func occurrences(of text: String, in document: WordDocument) -> Int {
        var copy = document
        return replace(text, with: text, in: &copy)
    }

    /// Replaces every `text` in the body and its tables, keeping each match's
    /// formatting. Text in tracked changes, fields and the like is left alone.
    @discardableResult
    static func replace(_ text: String, with replacement: String, in document: inout WordDocument) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 0
        document.body = document.body.map { replace(text, with: replacement, in: $0, count: &count) }
        return count
    }

    private static func replace(_ text: String, with replacement: String, in block: Block, count: inout Int) -> Block {
        switch block {
        case .paragraph(var paragraph):
            paragraph.inlines = replace(text, with: replacement, in: paragraph.inlines, count: &count)
            return .paragraph(paragraph)
        case .table(var table):
            for row in table.rows.indices {
                for cell in table.rows[row].cells.indices {
                    table.rows[row].cells[cell].blocks = table.rows[row].cells[cell].blocks.map {
                        replace(text, with: replacement, in: $0, count: &count)
                    }
                }
            }
            return .table(table)
        case .preserved:
            return block
        }
    }

    /// Matches within each stretch of plain text runs, so a word split across
    /// runs is still found; the replacement takes the format of the run it starts in.
    private static func replace(_ text: String, with replacement: String, in inlines: [Inline], count: inout Int) -> [Inline] {
        var result: [Inline] = []
        var stretch: [Inline] = []
        func flush() {
            result += replaced(text, with: replacement, in: stretch, count: &count)
            stretch = []
        }
        for inline in inlines {
            if case .text = inline.content, inline.revision == nil, inline.displayRuns == nil {
                stretch.append(inline)
            } else {
                flush()
                result.append(inline)
            }
        }
        flush()
        return result
    }

    private static func replaced(_ text: String, with replacement: String, in runs: [Inline], count: inout Int) -> [Inline] {
        let strings = runs.map { inline -> String in
            if case .text(let string) = inline.content { return string }
            return ""
        }
        let joined = strings.joined()
        guard joined.contains(text) else { return runs }
        // Each character's run, so pieces of the result keep the formats they had.
        var owners: [Int] = []
        for (index, string) in strings.enumerated() { owners += Array(repeating: index, count: string.count) }
        var pieces: [(run: Int, text: String)] = []
        func add(_ string: String, run: Int) {
            guard !string.isEmpty else { return }
            if let last = pieces.last, last.run == run { pieces[pieces.count - 1].text += string } else { pieces.append((run, string)) }
        }
        let characters = Array(joined)
        // Characters that join across runs, such as an accent starting one, would put the owners out of step.
        guard owners.count == characters.count else { return runs }
        let target = Array(text)
        var index = 0
        while index < characters.count {
            if index + target.count <= characters.count, Array(characters[index..<(index + target.count)]) == target {
                add(replacement, run: owners[index])
                index += target.count
                count += 1
            } else {
                add(String(characters[index]), run: owners[index])
                index += 1
            }
        }
        return pieces.map { piece in
            var inline = runs[piece.run]
            inline.content = .text(piece.text)
            return inline
        }
    }
}
