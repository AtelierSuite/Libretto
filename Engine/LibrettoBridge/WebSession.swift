import Foundation
import LibrettoEngine

/// A place in the text: a paragraph, and how far into it, in UTF-16 units as
/// the page counts them. A tab, a break or a picture is one unit; a field or
/// a note reference is as long as what it shows; markers take no room.
struct TextPosition: Equatable {
    var paragraph: UUID
    var offset: Int
}

/// The document being edited, its undo history, and the edits the web app
/// makes: the web's counterpart of the Apple apps' text controller, working
/// on the model directly rather than on attributed text.
final class WebSession {
    var file: WebDocument
    var document: WordDocument {
        get { file.document }
        set { file.document = newValue }
    }

    /// The inlines the last render showed, by reference, which the page's
    /// edits name.
    private var references: [Inline] = []
    private(set) var marginMedia: [String: (path: String, id: String)] = [:]
    /// Each list paragraph's label at the last render, to tell the page which have changed.
    private var labels: [UUID: String] = [:]

    private var undoStack: [WordDocument] = []
    private var redoStack: [WordDocument] = []
    /// When typing last added an undo step, so that a run of typing undoes as one.
    private var lastTypingStep: Date?
    /// When this session's tracked changes are dated, so that they run together.
    private let revisionDate = Reviewer.now

    /// Counts edits, so the page knows to draw again and to autosave.
    private let sessionID = UUID()
    var revision: String { "\(sessionID.uuidString)/\(contentVersion)" }
    private(set) var contentVersion = 0
    private(set) var savedVersion = 0

    var isEdited: Bool { contentVersion != savedVersion }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(file: WebDocument, draft: Bool = false) {
        self.file = file
        if draft { savedVersion = -1 }
        if document.body.isEmpty { document.body = [.paragraph(Paragraph())] }
    }

    func markSaved() {
        savedVersion = contentVersion
    }

    // MARK: - Rendering

    func render() -> [String: Any] {
        var renderer = WebRenderer(document: document)
        let output = renderer.render()
        references = renderer.references
        marginMedia = renderer.marginMedia
        labels = currentLabels()
        return output
    }

    /// The labels of list paragraphs that changed since they were drawn, which
    /// splitting, joining or deleting list items moves on.
    func changedLabels() -> [String: String] {
        let current = currentLabels()
        var changed: [String: String] = [:]
        for (id, label) in current where labels[id] != label { changed[id.uuidString] = label }
        for id in labels.keys where current[id] == nil { changed[id.uuidString] = "" }
        labels = current
        return changed
    }

    private func currentLabels() -> [UUID: String] {
        var counter = ListCounter(styles: document.styles, numbering: document.numbering)
        var result: [UUID: String] = [:]
        Self.forEachParagraph(in: document.body) { paragraph in
            if let label = counter.label(for: paragraph.properties) { result[paragraph.id] = label }
        }
        return result
    }

    // MARK: - Undo

    /// Keeps the document as it is, to come back to. Typing within a couple of
    /// seconds of the last typing joins its step.
    private func recordUndo(typing: Bool = false) {
        let now = Date()
        if typing, let last = lastTypingStep, now.timeIntervalSince(last) < 2, !undoStack.isEmpty {
            lastTypingStep = now
            return
        }
        lastTypingStep = typing ? now : nil
        undoStack.append(document)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func changed() {
        contentVersion += 1
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(document)
        document = previous
        lastTypingStep = nil
        changed()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(document)
        document = next
        lastTypingStep = nil
        changed()
    }

    // MARK: - Reading the page's edits

    /// Takes the page's text back: blocks it left alone come back as `{id}`,
    /// the rest as what the page shows of them, naming the inlines they were
    /// drawn from.
    ///
    /// Typing joins the undo step of the typing before it, unless `newStep`
    /// says this edit starts one: the page says so after a Return, a paste or
    /// a move of the caret elsewhere.
    func edit(_ blocks: [[String: Any]], newStep: Bool = false, author: String? = nil, trackText: Bool = false) -> Bool {
        var originals: [UUID: Block] = [:]
        var rows: [UUID: TableRow] = [:]
        var cells: [UUID: TableCell] = [:]
        Self.index(document.body, blocks: &originals, rows: &rows, cells: &cells)
        var reader = Reader(
            references: references, originals: originals, rows: rows, cells: cells, package: document.package,
            linkStyleID: linkStyleID, author: author ?? Reviewer.name, date: revisionDate
        )
        var body = reader.blocks(blocks)
        if body.isEmpty { body = [.paragraph(Paragraph())] }
        // A table must be followed by a paragraph, which Word insists on.
        if case .paragraph = body.last {} else { body.append(.paragraph(Paragraph())) }
        guard body != document.body else { return true }
        if trackText && document.trackRevisions {
            Self.mapParagraphs(in: &body) { paragraph in
                guard case .paragraph(let old) = originals[paragraph.id], paragraph.inlines != old.inlines else { return }
                trackReplacement(from: old, to: &paragraph, author: author ?? Reviewer.name)
            }
        }
        if document.protection != nil {
            var candidate = document
            candidate.body = body
            guard reader.package == document.package, document.permits(candidate, edit: .typing) else { return false }
        }
        if newStep { lastTypingStep = nil }
        recordUndo(typing: true)
        document.body = body
        if reader.package != document.package { document.package = reader.package }
        changed()
        return true
    }

    private func trackReplacement(from old: Paragraph, to new: inout Paragraph, author: String) {
        func boundary(_ inline: Inline) -> Bool {
            if case .text = inline.content { return false }
            return true
        }
        let boundaries = old.inlines.filter(boundary)
        guard boundaries == new.inlines.filter(boundary) else { return }
        let before = old.inlines.split(omittingEmptySubsequences: false, whereSeparator: boundary)
        let after = new.inlines.split(omittingEmptySubsequences: false, whereSeparator: boundary)
        var result: [Inline] = []
        for index in before.indices {
            if index > 0 { result.append(boundaries[index - 1]) }
            if before[index].elementsEqual(after[index]) { result.append(contentsOf: before[index]) }
            else { result += trackedText(Array(before[index]), Array(after[index]), author: author) }
        }
        new.inlines = result
    }

    private func trackedText(_ old: [Inline], _ new: [Inline], author: String) -> [Inline] {
        let before = old.map(\.plainText).joined(), after = new.map(\.plainText).joined()
        guard before != after else { return new }
        let prefix = zip(before, after).prefix { $0 == $1 }.count
        let a = before.dropFirst(prefix), b = after.dropFirst(prefix)
        let suffix = zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
        let start = before.prefix(prefix).utf16.count
        let removed = a.dropLast(suffix).utf16.count
        let inserted = b.dropLast(suffix).utf16.count
        let original = split(old, at: start..<(start + removed))
        let replacement = split(new, at: start..<(start + inserted))
        var result: [Inline] = []
        var offset = 0
        for inline in original.inlines {
            let end = offset + length(of: inline)
            if end <= start { result.append(inline) }
            offset = end
        }
        for var inline in original.inlines[original.selected] {
            if inline.revision?.kind.adds == true && inline.revision?.author == author { continue }
            if inline.revision == nil { inline.revision = Revision(kind: .deletion, author: author, date: revisionDate) }
            result.append(inline)
        }
        for var inline in replacement.inlines[replacement.selected] {
            inline.revision = Revision(kind: .insertion, author: author, date: revisionDate)
            result.append(inline)
        }
        offset = 0
        for inline in original.inlines {
            if offset >= start + removed { result.append(inline) }
            offset += length(of: inline)
        }
        return InlineNormalizer.normalized(result)
    }

    private static func index(
        _ blocks: [Block], blocks originals: inout [UUID: Block], rows: inout [UUID: TableRow], cells: inout [UUID: TableCell]
    ) {
        for block in blocks {
            originals[block.id] = block
            guard case .table(let table) = block else { continue }
            for row in table.rows {
                rows[row.id] = row
                for cell in row.cells {
                    cells[cell.id] = cell
                    index(cell.blocks, blocks: &originals, rows: &rows, cells: &cells)
                }
            }
        }
    }

    /// Reads the page's blocks, as `AttributedReader` reads attributed text.
    struct Reader {
        let references: [Inline]
        let originals: [UUID: Block]
        let rows: [UUID: TableRow]
        let cells: [UUID: TableCell]
        /// Markers already placed: a run the browser split carries its markers twice.
        var placedMarkers: Set<Int> = []
        /// Who typed what the page marks as a tracked change, and when.
        var author: String?
        var date: String?
        /// The package, which links pasted in are added to.
        var package: DocumentPackage
        var linkStyleID: String?
        private var links: [String: Hyperlink] = [:]

        init(
            references: [Inline], originals: [UUID: Block], rows: [UUID: TableRow], cells: [UUID: TableCell],
            package: DocumentPackage, linkStyleID: String? = nil, author: String? = nil, date: String? = nil
        ) {
            self.references = references
            self.originals = originals
            self.rows = rows
            self.cells = cells
            self.package = package
            self.linkStyleID = linkStyleID
            self.author = author
            self.date = date
        }

        private mutating func hyperlink(to address: String) -> Hyperlink {
            if let known = links[address] { return known }
            let link = WebSession.hyperlink(to: address, in: &package)
            links[address] = link
            return link
        }

        mutating func blocks(_ list: [[String: Any]]) -> [Block] {
            Self.uniquing(list.compactMap { block($0) })
        }

        private mutating func block(_ json: [String: Any]) -> Block? {
            let id = (json["id"] as? String).flatMap(UUID.init(uuidString:))
            switch json["k"] as? String {
            case nil:
                // Untouched since it was drawn.
                return id.flatMap { originals[$0] }
            case "t":
                guard let id, case .table(var table) = originals[id] else { return nil }
                let rowsJSON = json["rows"] as? [[String: Any]] ?? []
                table.rows = rowsJSON.compactMap { rowJSON -> TableRow? in
                    guard let rowID = (rowJSON["id"] as? String).flatMap(UUID.init(uuidString:)),
                          var row = rows[rowID] else { return nil }
                    let byID = Dictionary((rowJSON["c"] as? [[String: Any]] ?? []).compactMap { cellJSON -> (UUID, [[String: Any]])? in
                        guard let cellID = (cellJSON["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
                        return (cellID, cellJSON["b"] as? [[String: Any]] ?? [])
                    }, uniquingKeysWith: { first, _ in first })
                    row.cells = row.cells.map { cell in
                        guard let blocksJSON = byID[cell.id] else { return cell }
                        var cell = cell
                        let blocks = self.blocks(blocksJSON)
                        cell.blocks = blocks.isEmpty ? [.paragraph(Paragraph())] : blocks
                        return cell
                    }
                    return row
                }
                return table.rows.isEmpty ? nil : .table(table)
            case "x":
                return id.flatMap { originals[$0] }
            default:
                return .paragraph(paragraph(json, id: id))
            }
        }

        private mutating func paragraph(_ json: [String: Any], id: UUID?) -> Paragraph {
            var paragraph: Paragraph
            if let id, case .paragraph(let original) = originals[id] {
                paragraph = original
            } else {
                paragraph = Paragraph()
            }
            // A host that keeps its own paragraphs names the ones it splits off itself.
            if let newID = (json["nid"] as? String).flatMap(UUID.init(uuidString:)) {
                paragraph = paragraph.splitCopy()
                paragraph.id = newID
                paragraph.markRevision = nil
            }
            // The paragraph's mark, put in or taken out while changes were tracked; empty for neither.
            if let mark = json["mrv"] as? String {
                paragraph.markRevision = mark.isEmpty ? nil
                    : Revision(kind: mark == "del" ? .deletion : .insertion, author: author, date: date)
            }
            var inlines: [Inline] = []
            var last: Inline?
            for run in json["r"] as? [[String: Any]] ?? [] {
                for marker in run["m"] as? [Int] ?? [] where references.indices.contains(marker) {
                    if placedMarkers.insert(marker).inserted { inlines.append(references[marker]) }
                }
                let reference = (run["r"] as? Int).flatMap { references.indices.contains($0) ? references[$0] : nil }
                var template = reference ?? last ?? Inline(.text(""))
                if let patch = run["p"] as? [String: Any] { Self.apply(patch, to: &template.format.style) }
                if let mark = run["rv"] as? String {
                    template.revision = Revision(kind: mark == "del" ? .deletion : .insertion, author: author, date: date)
                }
                if let address = run["href"] as? String {
                    if address.isEmpty {
                        template.hyperlink = nil
                    } else {
                        template.hyperlink = hyperlink(to: address)
                        if let linkStyleID { template.format.style.characterStyleID = linkStyleID }
                    }
                }
                let kind = run["k"] as? String
                let text = run["t"] as? String ?? ""
                switch kind {
                case "tab": inlines.append(Inline(.tab, format: template.format, hyperlink: template.hyperlink, revision: template.revision))
                case "br": inlines.append(Inline(.lineBreak, format: template.format, hyperlink: template.hyperlink, revision: template.revision))
                case "page": inlines.append(Inline(.pageBreak, format: template.format, hyperlink: nil, revision: template.revision))
                case "col": inlines.append(Inline(.columnBreak, format: template.format, hyperlink: nil, revision: template.revision))
                case "img":
                    if let reference, reference.displayImage != nil { inlines.append(reference) }
                    else if let reference, case .image = reference.content { inlines.append(reference) }
                case "tok":
                    guard let reference else {
                        inlines += Self.textInlines(text, like: template)
                        break
                    }
                    if case .note = reference.content {
                        inlines.append(reference)
                    } else if text == WebRenderer.display(of: reference, noteNumbers: [:]) || run["same"] as? Bool == true {
                        inlines.append(reference)
                    } else if !text.isEmpty {
                        // Edited: what it was is gone, and what is left is plain text.
                        inlines += Self.textInlines(text, like: template)
                    }
                default:
                    inlines += Self.textInlines(text, like: template)
                }
                last = template
            }
            for marker in json["m"] as? [Int] ?? [] where references.indices.contains(marker) {
                if placedMarkers.insert(marker).inserted { inlines.append(references[marker]) }
            }
            paragraph.inlines = InlineNormalizer.normalized(inlines)
            return paragraph
        }

        /// Text typed or kept, its line breaks as breaks, in the look of the run it was typed in.
        private static func textInlines(_ text: String, like template: Inline) -> [Inline] {
            var result: [Inline] = []
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\r" })
            for (index, line) in lines.enumerated() {
                if index > 0 {
                    result.append(Inline(.lineBreak, format: template.format, hyperlink: template.hyperlink, revision: template.revision))
                }
                if !line.isEmpty {
                    result.append(Inline(.text(String(line)), format: template.format, hyperlink: template.hyperlink,
                                         revision: template.revision))
                }
            }
            return result
        }

        /// Splitting a paragraph leaves two with the same ID. The last keeps
        /// what belongs to the paragraph mark, as in Word; the others get copies.
        static func uniquing(_ blocks: [Block]) -> [Block] {
            var remaining: [UUID: Int] = [:]
            for block in blocks { remaining[block.id, default: 0] += 1 }
            guard remaining.values.contains(where: { $0 > 1 }) else { return blocks }
            return blocks.map { block in
                let id = block.id
                remaining[id, default: 1] -= 1
                guard remaining[id, default: 0] > 0 else { return block }
                switch block {
                case .paragraph(let paragraph): return .paragraph(paragraph.splitCopy())
                case .table(var table):
                    table.id = UUID()
                    table.originalXML = nil
                    return .table(table)
                case .preserved(var preserved):
                    preserved.id = UUID()
                    return .preserved(preserved)
                }
            }
        }

        /// Run formatting the page set on text as it was typed, such as bold
        /// turned on with nothing selected.
        static func apply(_ patch: [String: Any], to style: inout RunStyle) {
            for (key, value) in patch {
                let flag = value as? Bool
                switch key {
                case "b": style.isBold = flag
                case "i": style.isItalic = flag
                case "u": style.underline = flag
                case "x": style.isStruckThrough = flag
                case "v": style.verticalAlignment = (value as? String).flatMap(RunStyle.VerticalPosition.init(rawValue:))
                case "f": style.setFont(value as? String)
                case "z": style.fontSize = value as? Int
                case "c": style.colorHex = value as? String
                case "hl": style.highlight = value as? String
                default: break
                }
            }
        }
    }

    // MARK: - Positions

    static func forEachParagraph(in blocks: [Block], _ body: (Paragraph) -> Void) {
        for block in blocks {
            switch block {
            case .paragraph(let paragraph): body(paragraph)
            case .table(let table):
                for row in table.rows { for cell in row.cells { forEachParagraph(in: cell.blocks, body) } }
            case .preserved: break
            }
        }
    }

    static func mapParagraphs(in blocks: inout [Block], _ change: (inout Paragraph) -> Void) {
        for index in blocks.indices {
            switch blocks[index] {
            case .paragraph(var paragraph):
                change(&paragraph)
                blocks[index] = .paragraph(paragraph)
            case .table(var table):
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        mapParagraphs(in: &table.rows[row].cells[cell].blocks, change)
                    }
                }
                blocks[index] = .table(table)
            case .preserved: break
            }
        }
    }

    /// The paragraphs from `start`'s to `end`'s, in reading order, with the
    /// stretch of each that is selected.
    private func selectedRanges(from start: TextPosition, to end: TextPosition) -> [UUID: Range<Int>] {
        var order: [Paragraph] = []
        Self.forEachParagraph(in: document.body) { order.append($0) }
        guard var first = order.firstIndex(where: { $0.id == start.paragraph }),
              var last = order.firstIndex(where: { $0.id == end.paragraph }) else { return [:] }
        var (startOffset, endOffset) = (start.offset, end.offset)
        if first > last || (first == last && startOffset > endOffset) {
            swap(&first, &last)
            swap(&startOffset, &endOffset)
        }
        var result: [UUID: Range<Int>] = [:]
        for index in first...last {
            let length = length(of: order[index])
            let lower = index == first ? min(startOffset, length) : 0
            let upper = index == last ? min(endOffset, length) : length
            result[order[index].id] = lower..<max(lower, upper)
        }
        return result
    }

    private func length(of paragraph: Paragraph) -> Int {
        paragraph.inlines.reduce(0) { $0 + length(of: $1) }
    }

    private func length(of inline: Inline) -> Int {
        switch inline.content {
        case .text(let text): return text.utf16.count
        case .tab, .lineBreak, .pageBreak, .columnBreak, .image: return 1
        default:
            if inline.content.isMarker { return 0 }
            return WebRenderer.display(of: inline, noteNumbers: NoteNumbering.numbers(in: document))?.utf16.count ?? 0
        }
    }

    /// The paragraph's inlines with the stretch `range` split off from the rest,
    /// and the indices of the inlines it now covers.
    private func split(_ inlines: [Inline], at range: Range<Int>) -> (inlines: [Inline], selected: Range<Int>) {
        var result: [Inline] = []
        var location = 0
        var first: Int?
        var last = 0
        for inline in inlines {
            let length = length(of: inline)
            let start = location
            let end = location + length
            location = end
            guard case .text(let text) = inline.content, length > 0 else {
                let overlaps = length > 0 ? start < range.upperBound && end > range.lowerBound
                    : range.isEmpty ? false : start > range.lowerBound && start < range.upperBound
                if overlaps {
                    if first == nil { first = result.count }
                    last = result.count + 1
                }
                result.append(inline)
                continue
            }
            let utf16 = Array(text.utf16)
            let cuts = [start, max(start, min(end, range.lowerBound)), max(start, min(end, range.upperBound)), end]
            for piece in 0..<3 where cuts[piece + 1] > cuts[piece] {
                var part = inline
                let slice = utf16[(cuts[piece] - start)..<(cuts[piece + 1] - start)]
                part.content = .text(String(decoding: slice, as: UTF16.self))
                if piece == 1 {
                    if first == nil { first = result.count }
                    last = result.count + 1
                }
                result.append(part)
            }
        }
        return (result, (first ?? result.count)..<max(first ?? result.count, last))
    }

    // MARK: - Character formatting

    /// Changes the run formatting of the selected text.
    func editRuns(from start: TextPosition, to end: TextPosition, _ change: (inout RunStyle, _ paragraphStyleID: String?) -> Void) {
        let ranges = selectedRanges(from: start, to: end)
        guard !ranges.isEmpty else { return }
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            guard let range = ranges[paragraph.id], !range.isEmpty else { return }
            var (inlines, selected) = split(paragraph.inlines, at: range)
            for index in selected where !inlines[index].content.isMarker {
                change(&inlines[index].format.style, paragraph.properties.styleID)
            }
            paragraph.inlines = InlineNormalizer.normalized(inlines)
        }
        changed()
    }

    /// The selection's look, resolved, at its start: what the toolbar shows.
    func resolvedStyle(at position: TextPosition) -> RunStyle {
        var found: RunStyle?
        Self.forEachParagraph(in: document.body) { paragraph in
            guard found == nil, paragraph.id == position.paragraph else { return }
            var location = 0
            var style = paragraph.inlines.first?.format.style ?? RunStyle()
            for inline in paragraph.inlines where !inline.content.isMarker {
                if location >= position.offset, location > 0 { break }
                style = inline.format.style
                location += length(of: inline)
            }
            found = document.styles.resolvedRunStyle(
                style, paragraphStyleID: paragraph.properties.styleID ?? document.styles.defaultParagraphStyleID
            )
        }
        return found ?? RunStyle()
    }

    /// Sets an on/off property, leaving it to the style where the style already says the same.
    func setFlag(_ key: WritableKeyPath<RunStyle, Bool?>, to value: Bool, from start: TextPosition, to end: TextPosition) {
        let styles = document.styles
        editRuns(from: start, to: end) { style, paragraphStyleID in
            var probe = style
            probe[keyPath: key] = nil
            let inherited = styles.resolvedRunStyle(probe, paragraphStyleID: paragraphStyleID ?? styles.defaultParagraphStyleID)[keyPath: key] ?? false
            style[keyPath: key] = inherited == value ? nil : value
        }
    }

    // MARK: - Paragraph formatting

    /// Changes the properties of every paragraph the selection touches.
    func editParagraphs(from start: TextPosition, to end: TextPosition, _ change: (inout ParagraphProperties) -> Void) {
        let ranges = selectedRanges(from: start, to: end)
        guard !ranges.isEmpty else { return }
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            if ranges[paragraph.id] != nil { change(&paragraph.properties) }
        }
        changed()
    }

    func applyParagraphStyle(_ id: String, from start: TextPosition, to end: TextPosition) {
        let isDefault = id == document.styles.defaultParagraphStyleID
        editParagraphs(from: start, to: end) { $0.styleID = isDefault ? nil : id }
    }

    func applyParagraphStyle(_ choice: ParagraphStyleChoice, from start: TextPosition, to end: TextPosition) {
        let before = document
        let id = document.styles.ensureStyle(choice)
        applyParagraphStyle(id, from: start, to: end)
        // The style added is undone with the paragraphs put in it.
        if undoStack.last != before, let index = undoStack.indices.last { undoStack[index] = before }
    }

    func toggleList(_ kind: ListKind, from start: TextPosition, to end: TextPosition) {
        let before = document
        let styles = document.styles
        let isOn = listKind(at: start) == kind
        let numberingID = isOn ? 0 : neighbouringList(of: kind, before: start.paragraph) ?? document.numbering.numberingID(for: kind)
        editParagraphs(from: start, to: end) { properties in
            if isOn {
                var probe = properties
                probe.list = nil
                let styleHasList = ListCounter.listReference(styles.resolvedParagraphProperties(probe)) != nil
                properties.list = styleHasList ? ListReference(numberingID: 0, level: 0) : nil
            } else {
                properties.list = ListReference(numberingID: numberingID, level: properties.list?.level ?? 0)
            }
        }
        if let index = undoStack.indices.last, undoStack[index] != before { undoStack[index] = before }
    }

    /// The kind of list the paragraph at `position` is in, if any.
    func listKind(at position: TextPosition) -> ListKind? {
        var kind: ListKind?
        Self.forEachParagraph(in: document.body) { paragraph in
            guard paragraph.id == position.paragraph,
                  let list = ListCounter.listReference(document.styles.resolvedParagraphProperties(paragraph.properties))
            else { return }
            kind = document.numbering.kind(of: list.numberingID)
        }
        return kind
    }

    /// The list just before the paragraph, if it is of the kind wanted, so a
    /// list carries on rather than starting over.
    private func neighbouringList(of kind: ListKind, before id: UUID) -> Int? {
        var previous: ListReference?
        var found: ListReference?
        var done = false
        Self.forEachParagraph(in: document.body) { paragraph in
            guard !done else { return }
            if paragraph.id == id {
                found = previous
                done = true
                return
            }
            previous = ListCounter.listReference(document.styles.resolvedParagraphProperties(paragraph.properties))
        }
        guard let found, document.numbering.kind(of: found.numberingID) == kind else { return nil }
        return found.numberingID
    }

    func indent(by step: Int, from start: TextPosition, to end: TextPosition) {
        let styles = document.styles
        editParagraphs(from: start, to: end) { properties in
            let resolved = styles.resolvedParagraphProperties(properties)
            if let list = ListCounter.listReference(resolved) {
                properties.list = ListReference(numberingID: list.numberingID, level: min(8, max(0, list.level + step)))
            } else {
                properties.indentLeft = max(0, (properties.indentLeft ?? resolved.indentLeft ?? 0) + step * 720)
            }
        }
    }

    // MARK: - Inserting

    /// Puts a block in after the paragraph `id`, or in its place if it is empty.
    private func insertBlock(_ block: Block, after id: UUID) {
        recordUndo()
        func insert(into blocks: inout [Block]) -> Bool {
            for index in blocks.indices {
                switch blocks[index] {
                case .paragraph(let paragraph) where paragraph.id == id:
                    let isEmpty = paragraph.inlines.allSatisfy { $0.content.isMarker }
                    if isEmpty, paragraph.section == nil {
                        blocks.insert(block, at: index)
                    } else {
                        blocks.insert(block, at: index + 1)
                    }
                    if index + 2 > blocks.count - 1 || { if case .paragraph = blocks[min(blocks.count - 1, index + (isEmpty ? 1 : 2))] { return false } else { return true } }() {
                        blocks.insert(.paragraph(Paragraph()), at: index + (isEmpty && paragraph.section == nil ? 1 : 2))
                    }
                    return true
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices where insert(into: &table.rows[row].cells[cell].blocks) {
                            blocks[index] = .table(table)
                            return true
                        }
                    }
                default:
                    continue
                }
            }
            return false
        }
        if !insert(into: &document.body) { document.body.append(block) }
        changed()
    }

    func insertTable(rows: Int, columns: Int, after id: UUID) {
        let setup = document.pageSetup
        let columnWidth = (setup.width - setup.marginLeft - setup.marginRight) / max(1, columns)
        let table = Table(
            rows: (0..<max(1, rows)).map { _ in
                TableRow(cells: (0..<max(1, columns)).map { _ in TableCell(blocks: [.paragraph(Paragraph())]) })
            },
            gridColumns: Array(repeating: columnWidth, count: max(1, columns)), preservedPropertiesXML: nil,
            styleID: nil, hasBorders: true
        )
        insertBlock(.table(table), after: id)
    }

    /// Puts a picture in at `position`, no wider than the text.
    func insertImage(_ data: Data, at position: TextPosition, width: Double, height: Double) throws {
        let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        let isJPEG = data.starts(with: [0xFF, 0xD8, 0xFF])
        let isGIF = data.starts(with: Array("GIF8".utf8))
        guard isPNG || isJPEG || isGIF else { throw WebDocument.Failure(errorDescription: "Unsupported picture.") }
        let fileExtension = isPNG ? "png" : isJPEG ? "jpeg" : "gif"
        let id = document.package.unusedRelationshipID()
        document.package.addedMedia[id] = DocumentPackage.AddedMedia(
            path: "word/media/\(id).\(fileExtension)", data: data, fileExtension: fileExtension,
            contentType: "image/\(fileExtension)"
        )
        let scale = min(1, document.pageSetup.contentWidth / max(1, width))
        let image = InlineImage(relationshipID: id, width: width * scale, height: height * scale, xml: nil)
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            guard paragraph.id == position.paragraph else { return }
            var inlines = paragraph.inlines
            let index = cut(&inlines, at: position.offset)
            let format = (index > 0 ? inlines[index - 1].format : inlines.first?.format) ?? RunFormat()
            inlines.insert(Inline(.image(image), format: format), at: index)
            paragraph.inlines = InlineNormalizer.normalized(inlines)
        }
        changed()
    }

    // MARK: - Tables

    /// Changes the table holding the cell `id`, given the cell's row and grid column.
    func editTable(containing cellID: UUID, _ change: (inout Table, _ row: Int, _ column: Int) -> Void) {
        func edit(_ blocks: inout [Block]) -> Bool {
            for index in blocks.indices {
                guard case .table(var table) = blocks[index] else { continue }
                for (rowIndex, row) in table.rows.enumerated() {
                    if let cellIndex = row.cells.firstIndex(where: { $0.id == cellID }) {
                        let column = TableEditing.gridStarts(of: row)[cellIndex]
                        change(&table, rowIndex, column)
                        blocks[index] = table.rows.isEmpty ? .paragraph(Paragraph()) : .table(table)
                        return true
                    }
                    for cellIndex in row.cells.indices where edit(&table.rows[rowIndex].cells[cellIndex].blocks) {
                        blocks[index] = .table(table)
                        return true
                    }
                }
            }
            return false
        }
        recordUndo()
        var body = document.body
        guard edit(&body) else {
            undoStack.removeLast()
            return
        }
        document.body = body
        changed()
    }

    func deleteTable(containing cellID: UUID) {
        editTable(containing: cellID) { table, _, _ in table.rows = [] }
    }

    /// Divides the text at `offset` and returns the index of the inline that
    /// starts there: before the markers at that place, or after them.
    private func cut(_ inlines: inout [Inline], at offset: Int, afterMarkers: Bool = false) -> Int {
        var location = 0
        var index = 0
        while index < inlines.count {
            let inline = inlines[index]
            let length = length(of: inline)
            if length == 0 {
                if location == offset, !afterMarkers { return index }
                index += 1
                continue
            }
            if offset <= location { return index }
            if offset < location + length, case .text(let text) = inline.content {
                let utf16 = Array(text.utf16)
                var head = inline
                var tail = inline
                head.content = .text(String(decoding: utf16[..<(offset - location)], as: UTF16.self))
                tail.content = .text(String(decoding: utf16[(offset - location)...], as: UTF16.self))
                inlines.replaceSubrange(index...index, with: [head, tail])
                return index + 1
            }
            location += length
            index += 1
        }
        return inlines.count
    }

    /// Two places in reading order.
    private func ordered(_ first: TextPosition, _ second: TextPosition) -> (TextPosition, TextPosition) {
        if first.paragraph == second.paragraph {
            return first.offset <= second.offset ? (first, second) : (second, first)
        }
        var order: [UUID] = []
        Self.forEachParagraph(in: document.body) { order.append($0.id) }
        let a = order.firstIndex(of: first.paragraph) ?? 0
        let b = order.firstIndex(of: second.paragraph) ?? 0
        return a <= b ? (first, second) : (second, first)
    }

    // MARK: - Links

    private var linkStyleID: String? {
        document.styles.styles.values.first { $0.kind == .character && $0.name == "Hyperlink" }?.id
    }

    /// An address as typed, as the link Word reads: a bookmark for `#name`,
    /// mail for an address with `@`, the web for the rest.
    static func hyperlink(to address: String, in package: inout DocumentPackage) -> Hyperlink {
        let trimmed = address.trimmed
        if trimmed.hasPrefix("#") {
            let anchor = String(trimmed.dropFirst())
            return Hyperlink(
                relationshipID: nil, anchor: anchor, url: nil,
                attributesXML: " w:anchor=\"\(XMLLite.escape(anchor))\" w:history=\"1\""
            )
        }
        var target = "https://" + trimmed
        if trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression) != nil {
            target = trimmed
        } else if trimmed.contains("@"), !trimmed.contains("/") {
            target = "mailto:" + trimmed
        }
        let id = package.unusedRelationshipID()
        package.addedLinks[id] = target
        return Hyperlink(relationshipID: id, anchor: nil, url: URL(string: target), attributesXML: " r:id=\"\(id)\" w:history=\"1\"")
    }

    /// Links the selected text to `address`. Given `text`, the selection is
    /// replaced by it; with nothing selected, it goes in as the link.
    func makeLink(address: String, text: String?, from first: TextPosition, to second: TextPosition) {
        let (start, end) = ordered(first, second)
        let before = document
        let link = Self.hyperlink(to: address, in: &document.package)
        let style = linkStyleID
        func linked(_ format: RunFormat) -> RunFormat {
            var format = format
            if let style { format.style.characterStyleID = style }
            return format
        }
        if let text, !text.isEmpty, start.paragraph == end.paragraph, !text.contains("\n") {
            recordUndo()
            Self.mapParagraphs(in: &document.body) { paragraph in
                guard paragraph.id == start.paragraph else { return }
                var inlines = paragraph.inlines
                let upper = cut(&inlines, at: end.offset)
                let lower = cut(&inlines, at: start.offset, afterMarkers: true)
                let removed = lower < upper ? Array(inlines[lower..<upper]) : []
                let like = removed.first { !$0.content.isMarker } ?? (lower > 0 ? inlines[lower - 1] : inlines.first)
                var kept = removed.filter { $0.content.isMarker }
                kept.insert(Inline(.text(text), format: linked(like?.format ?? RunFormat()), hyperlink: link), at: 0)
                inlines.replaceSubrange(lower..<max(lower, upper), with: kept)
                paragraph.inlines = InlineNormalizer.normalized(inlines)
            }
            changed()
        } else {
            editInlines(from: start, to: end) { inline in
                inline.hyperlink = link
                inline.format = linked(inline.format)
            }
        }
        if let index = undoStack.indices.last, undoStack[index] != before { undoStack[index] = before }
    }

    /// Unlinks the selected text, leaving it.
    func removeLink(from start: TextPosition, to end: TextPosition) {
        let styles = document.styles
        editInlines(from: start, to: end) { inline in
            inline.hyperlink = nil
            if let style = inline.format.style.characterStyleID, styles.styles[style]?.name == "Hyperlink" {
                inline.format.style.characterStyleID = nil
            }
        }
    }

    private func editInlines(from start: TextPosition, to end: TextPosition, _ change: (inout Inline) -> Void) {
        let ranges = selectedRanges(from: start, to: end)
        guard !ranges.isEmpty else { return }
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            guard let range = ranges[paragraph.id], !range.isEmpty else { return }
            var (inlines, selected) = split(paragraph.inlines, at: range)
            for index in selected where !inlines[index].content.isMarker { change(&inlines[index]) }
            paragraph.inlines = InlineNormalizer.normalized(inlines)
        }
        changed()
    }

    func bookmarks(includingHidden: Bool = false) -> [[String: Any]] {
        var results: [[String: Any]] = []
        Self.forEachParagraph(in: document.body) { paragraph in
            var offset = 0
            for inline in paragraph.inlines {
                if let name = BookmarkAnchors.marker(inline)?.name, includingHidden || !BookmarkAnchors.isHidden(name) {
                    results.append(["name": name, "p": paragraph.id.uuidString, "o": offset])
                }
                offset += length(of: inline)
            }
        }
        return results
    }

    func updateBookmark(_ name: String, replacement: String?) -> Bool {
        var next = document
        guard next.changeBookmark(name, to: replacement) else { return false }
        recordUndo()
        document = next
        changed()
        return true
    }

    func insertReference(_ name: String, at position: TextPosition) -> Bool {
        guard let text = Fields.bookmarkTexts(in: document.body)[name],
              let target = document.allParagraphs.first(where: { $0.id == position.paragraph }),
              (0...length(of: target)).contains(position.offset) else { return false }
        let shown = text.isEmpty ? name : text.replacingOccurrences(of: "\n", with: " ")
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            guard paragraph.id == position.paragraph else { return }
            let at = cut(&paragraph.inlines, at: position.offset, afterMarkers: true)
            let format = paragraph.inlines.prefix(at).last?.format ?? paragraph.inlines.first?.format ?? RunFormat()
            paragraph.inlines.insert(contentsOf: Fields.inlines(code: "REF " + name + " \\h", result: shown, format: format), at: at)
        }
        changed()
        return true
    }

    func addBookmark(_ name: String, from first: TextPosition, to second: TextPosition) -> Bool {
        guard !name.isEmpty, BookmarkAnchors.validName(name) == name,
              !BookmarkAnchors.names(in: document.body).contains(where: { $0.lowercased() == name.lowercased() }) else { return false }
        let (start, end) = ordered(first, second)
        let id = document.nextBookmarkID
        let paragraphs = document.allParagraphs
        for position in [start, end] {
            guard let paragraph = paragraphs.first(where: { $0.id == position.paragraph }),
                  (0...length(of: paragraph)).contains(position.offset) else { return false }
        }
        recordUndo()
        Self.mapParagraphs(in: &document.body) { paragraph in
            if paragraph.id == start.paragraph {
                let index = cut(&paragraph.inlines, at: start.offset, afterMarkers: true)
                paragraph.inlines.insert(BookmarkAnchors.start(id: id, name: name), at: index)
            }
            if paragraph.id == end.paragraph {
                let index = cut(&paragraph.inlines, at: end.offset, afterMarkers: start == end)
                paragraph.inlines.insert(BookmarkAnchors.end(id: id), at: index)
            }
        }
        changed()
        return true
    }

    // MARK: - Comments

    /// Where each comment's text starts and ends, by comment ID.
    func commentRanges() -> [String: (start: TextPosition, end: TextPosition, quote: String)] {
        var starts: [String: TextPosition] = [:]
        var quotes: [String: String] = [:]
        var open: Set<String> = []
        var result: [String: (start: TextPosition, end: TextPosition, quote: String)] = [:]
        Self.forEachParagraph(in: document.body) { paragraph in
            var location = 0
            for id in open { quotes[id, default: ""] += " " }
            for inline in paragraph.inlines {
                if let (kind, id) = CommentAnchors.marker(inline) {
                    if kind == "commentRangeStart" {
                        starts[id] = TextPosition(paragraph: paragraph.id, offset: location)
                        open.insert(id)
                    } else if kind == "commentRangeEnd", let start = starts[id] {
                        open.remove(id)
                        result[id] = (start, TextPosition(paragraph: paragraph.id, offset: location), quotes[id] ?? "")
                    }
                }
                if case .text(let text) = inline.content { for id in open { quotes[id, default: ""] += text } }
                location += length(of: inline)
            }
        }
        return result
    }

    private func anchor(_ comment: Comment, from start: TextPosition, to end: TextPosition) {
        let referenceStyle = document.styles.styles["CommentReference"] != nil ? "CommentReference" : nil
        Self.mapParagraphs(in: &document.body) { paragraph in
            guard paragraph.id == start.paragraph || paragraph.id == end.paragraph else { return }
            var inlines = paragraph.inlines
            if paragraph.id == end.paragraph {
                let index = cut(&inlines, at: end.offset)
                inlines.insert(contentsOf: CommentAnchors.end(comment.id, referenceStyleID: referenceStyle), at: index)
            }
            if paragraph.id == start.paragraph {
                let index = cut(&inlines, at: start.offset, afterMarkers: true)
                inlines.insert(CommentAnchors.start(comment.id), at: index)
            }
            paragraph.inlines = inlines
        }
        document.comments.append(comment)
    }

    private func newComment(_ text: String, author: String?) -> Comment {
        let name = author?.trimmed.isEmpty == false ? author!.trimmed : Reviewer.name
        let initials = String(name.split(separator: " ").prefix(3).compactMap(\.first)).uppercased()
        return Comment(
            id: document.unusedCommentID(), author: name, initials: initials, date: Reviewer.now,
            text: text, paraID: document.unusedCommentParaID()
        )
    }

    func addComment(_ text: String, author: String?, from first: TextPosition, to second: TextPosition) {
        let (start, end) = ordered(first, second)
        guard start != end else { return }
        recordUndo()
        anchor(newComment(text, author: author), from: start, to: end)
        changed()
    }

    /// Replies to a comment, on the same text.
    func reply(to parentID: String, text: String, author: String?) {
        guard let index = document.comments.firstIndex(where: { $0.id == parentID }),
              let range = commentRanges()[parentID] else { return }
        recordUndo()
        if document.comments[index].paraID == nil { document.comments[index].paraID = document.unusedCommentParaID() }
        var reply = newComment(text, author: author)
        reply.parentParaID = document.comments[index].paraID
        anchor(reply, from: range.start, to: range.end)
        changed()
    }

    func editComment(_ id: String, text: String) {
        guard let index = document.comments.firstIndex(where: { $0.id == id }) else { return }
        recordUndo()
        document.comments[index].text = text
        changed()
    }

    /// Resolves a comment, and its replies with it, or opens them again.
    func setCommentDone(_ id: String, _ isDone: Bool) {
        guard let index = document.comments.firstIndex(where: { $0.id == id }) else { return }
        recordUndo()
        if document.comments[index].paraID == nil { document.comments[index].paraID = document.unusedCommentParaID() }
        let paraID = document.comments[index].paraID
        for other in document.comments.indices
        where document.comments[other].id == id || document.comments[other].parentParaID == paraID {
            if document.comments[other].paraID == nil { document.comments[other].paraID = document.unusedCommentParaID() }
            document.comments[other].isDone = isDone
        }
        changed()
    }

    /// Deletes a comment, its replies, and the markers that tie them to the text.
    func deleteComment(_ id: String) {
        guard let comment = document.comments.first(where: { $0.id == id }) else { return }
        var ids: Set<String> = [id]
        if let paraID = comment.paraID {
            for reply in document.comments where reply.parentParaID == paraID { ids.insert(reply.id) }
        }
        recordUndo()
        document.comments.removeAll { ids.contains($0.id) }
        Self.mapParagraphs(in: &document.body) { paragraph in
            let kept = paragraph.inlines.filter { inline in CommentAnchors.marker(inline).map { !ids.contains($0.id) } ?? true }
            if kept.count != paragraph.inlines.count { paragraph.inlines = kept }
        }
        changed()
    }

    // MARK: - Document

    /// Accepts or rejects the changes in the selection, or the change at the caret.
    func resolveRevisions(accept: Bool, from first: TextPosition, to second: TextPosition) {
        let (start, end) = ordered(first, second)
        let before = document.body
        var body = document.body
        // Paragraphs whose marks are changes to settle too: the one the insertion point ends, or those selected through.
        var marks: Set<UUID> = []
        if start == end {
            Self.mapParagraphs(in: &body) { paragraph in
                guard paragraph.id == start.paragraph else { return }
                var location = 0
                var found: Int?
                for (index, inline) in paragraph.inlines.enumerated() {
                    let length = length(of: inline)
                    if length > 0, inline.revision != nil, start.offset >= location, start.offset <= location + length {
                        found = index
                        if start.offset < location + length { break }
                    }
                    location += length
                }
                guard let found, let revision = paragraph.inlines[found].revision else {
                    if start.offset >= location, paragraph.markRevision != nil { marks.insert(paragraph.id) }
                    return
                }
                func same(_ index: Int) -> Bool {
                    paragraph.inlines[index].revision == revision || paragraph.inlines[index].content.isMarker
                }
                var lower = found
                var upper = found + 1
                while lower > 0, same(lower - 1) { lower -= 1 }
                while upper < paragraph.inlines.count, same(upper) { upper += 1 }
                var inlines = paragraph.inlines
                inlines.replaceSubrange(lower..<upper, with: Revisions.resolve(Array(inlines[lower..<upper]), accept: accept))
                paragraph.inlines = InlineNormalizer.normalized(inlines)
            }
        } else {
            let ranges = selectedRanges(from: start, to: end)
            Self.mapParagraphs(in: &body) { paragraph in
                guard let range = ranges[paragraph.id], !range.isEmpty else { return }
                var (inlines, selected) = split(paragraph.inlines, at: range)
                inlines.replaceSubrange(selected, with: Revisions.resolve(Array(inlines[selected]), accept: accept))
                paragraph.inlines = InlineNormalizer.normalized(inlines)
                if paragraph.id != end.paragraph, paragraph.markRevision != nil { marks.insert(paragraph.id) }
            }
        }
        if !marks.isEmpty { Self.resolveMarks(of: marks, in: &body, accept: accept) }
        guard body != before else { return }
        recordUndo()
        document.body = body
        changed()
    }

    /// Settles the changes that are paragraphs' marks: a mark that goes joins its paragraph to the next,
    /// which keeps its own formatting, as when every change is settled.
    private static func resolveMarks(of ids: Set<UUID>, in blocks: inout [Block], accept: Bool) {
        var result: [Block] = []
        var joining: Paragraph?
        for block in blocks {
            switch block {
            case .paragraph(var paragraph):
                if let previous = joining {
                    paragraph.inlines = InlineNormalizer.normalized(previous.inlines + paragraph.inlines)
                    paragraph.originalXML = nil
                    joining = nil
                }
                if ids.contains(paragraph.id), let mark = paragraph.markRevision {
                    paragraph.markRevision = nil
                    paragraph.originalXML = nil
                    if accept != mark.kind.adds {
                        joining = paragraph
                        continue
                    }
                }
                result.append(.paragraph(paragraph))
            case .table(var table):
                if let previous = joining { result.append(.paragraph(previous)) }
                joining = nil
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        resolveMarks(of: ids, in: &table.rows[row].cells[cell].blocks, accept: accept)
                    }
                }
                result.append(.table(table))
            case .preserved:
                if let previous = joining { result.append(.paragraph(previous)) }
                joining = nil
                result.append(block)
            }
        }
        if let previous = joining { result.append(.paragraph(previous)) }
        blocks = result
    }

    func stopProtection() -> Bool {
        var updated = document
        guard updated.stopProtection() else { return false }
        recordUndo()
        document = updated
        changed()
        return true
    }

    func fillForm(_ id: String, value: String) -> Bool {
        var updated = document
        guard updated.editInspectorField(id, value: value) else { return false }
        recordUndo()
        document = updated
        changed()
        return true
    }

    func updateFields(_ pages: [String: Int], count: Int) {
        var positions: [UUID: Int] = [:]
        for (key, value) in pages {
            if let id = UUID(uuidString: key) { positions[id] = value }
        }
        var updated = document
        guard updated.refreshFields(pages: positions, count: count, fileName: file.fileName) else { return }
        recordUndo()
        document = updated
        changed()
    }

    func resolveStructure(_ id: String, accept: Bool) -> Bool {
        var updated = document
        guard updated.resolveStructure(id, accept: accept) else { return false }
        recordUndo()
        document = updated
        changed()
        return true
    }

    func acceptAllRevisions(_ accept: Bool) {
        recordUndo()
        document.resolveRevisions(accept: accept)
        changed()
    }

    func setTrackRevisions(_ isOn: Bool) {
        document.trackRevisions = isOn
        changed()
    }

    private var sectionEnds: [Int] {
        document.body.indices.filter {
            if case .paragraph(let paragraph) = document.body[$0] { return paragraph.section != nil }
            return false
        }
    }

    var pageNumberStarts: [Int?] {
        sectionEnds.map { index -> Int? in
            if case .paragraph(let paragraph) = document.body[index] { return paragraph.section?.pageNumberStart }
            return nil
        } + [document.pageSetup.pageNumberStart]
    }

    func setPageNumberStart(_ start: Int?, section: Int) -> Bool {
        let ends = sectionEnds
        guard (0...ends.count).contains(section), (0...9999).contains(start ?? 0) else { return false }
        if section == ends.count {
            setPageSetup { $0.pageNumberStart = start }
        } else if case .paragraph(var paragraph) = document.body[ends[section]] {
            recordUndo()
            paragraph.section?.pageNumberStart = start
            document.body[ends[section]] = .paragraph(paragraph)
            changed()
        }
        return true
    }

    func setPageSetup(_ change: (inout PageSetup) -> Void) {
        recordUndo()
        change(&document.pageSetup)
        changed()
    }

    // MARK: - Text documents

    /// The whole text of a plain text or source file.
    var text: String { PlainText.text(of: document) }

    /// Turns Markdown source into rich text to edit, or rich text back into
    /// source. Neither can be undone across, and neither is an edit to the
    /// file unless the rich text was changed.
    func setMarkdownRichText(_ rich: Bool) {
        guard file.format == .markdown, (document.sourceLanguage == nil) != rich else { return }
        let wasEdited = isEdited
        var unchanged = true
        if rich {
            let (document, kept) = MarkdownEditing.richText(from: document)
            self.document = document
            file.markdownKept = kept
        } else {
            unchanged = file.markdownKept.map { MarkdownEditing.isUnchanged(document, kept: $0) } ?? false
            document = MarkdownEditing.source(from: document, kept: file.markdownKept)
            file.markdownKept = nil
        }
        undoStack.removeAll()
        redoStack.removeAll()
        lastTypingStep = nil
        changed()
        if !wasEdited, unchanged { savedVersion = contentVersion }
    }

    /// Replaces the text of a plain text or source file.
    func setText(_ text: String) {
        guard text != self.text else { return }
        recordUndo(typing: true)
        let format = document.sourceLanguage != nil ? PlainText.codeFormat : RunFormat()
        document.body = PlainText.body(from: text, format: format)
        changed()
    }
}
