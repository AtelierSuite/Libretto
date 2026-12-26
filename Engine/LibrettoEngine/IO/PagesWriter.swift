#if canImport(CoreText)
import CoreText
#endif
import Foundation

/// Saves edits to a Pages document back into the Pages file it was read
/// from, leaving the rest of the file as it was.
///
/// The body's text is written afresh from the document. What Pages keeps
/// alongside the text, character by character, follows it as it moved:
/// paragraph and character styles, lists, links, comments, tracked changes
/// and the rest stay with the text they were on, and new or changed
/// formatting takes a style Pages already has, or a variation of one made
/// for it, as Pages itself makes them.
///
/// Unsupported table changes, new pictures and new headers
/// or footers are not written. `hasUnsavableChanges` tells
/// whether a document has any. A document Libretto cannot write back, such
/// as one from Pages '09, is saved as it was read.
public enum PagesWriter: Sendable {
    /// The package's files with the document's edits saved into them.
    public static func files(for document: WordDocument) throws -> [String: Data] {
        guard let source = document.pagesSource else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let files = try source.files()
        guard let body = source.body else { return files }
        if let original = body.original?.document, !canSaveSetup(document, over: original) {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }
        if body.isPageLayout && hasUnsavableChanges(document) { throw CocoaError(.fileWriteUnsupportedScheme) }
        var writer = try PagesBodyWriter(files: files, document: document, body: body)
        return try writer.write()
    }

    /// The document saved as a single file: a ZIP of the package, its entries stored, as Pages writes it.
    public static func data(for document: WordDocument) throws -> Data {
        try ZipArchive.archive(entries: ordered(files(for: document)), compressing: false)
    }

    /// The document saved as a package, or as a single file.
    public static func fileWrapper(for document: WordDocument, asPackage: Bool) throws -> FileWrapper {
        guard asPackage else { return FileWrapper(regularFileWithContents: try data(for: document)) }
        return directory(try files(for: document))
    }

    /// The files with the document's own first, as Pages lists them.
    private static func ordered(_ files: [String: Data]) -> [(path: String, data: Data)] {
        files.sorted { ($0.key == "Index/Document.iwa" ? 0 : 1, $0.key) < ($1.key == "Index/Document.iwa" ? 0 : 1, $1.key) }
            .map { ($0.key, $0.value) }
    }

    private static func directory(_ files: [String: Data]) -> FileWrapper {
        var folders: [String: [String: Data]] = [:]
        var children: [String: FileWrapper] = [:]
        for (path, data) in files {
            if let slash = path.firstIndex(of: "/") {
                folders[String(path[..<slash]), default: [:]][String(path[path.index(after: slash)...])] = data
            } else {
                children[path] = FileWrapper(regularFileWithContents: data)
            }
        }
        for (name, contents) in folders { children[name] = directory(contents) }
        for (name, child) in children { child.preferredFilename = name }
        return FileWrapper(directoryWithFileWrappers: children)
    }

    static func pictures(_ document: WordDocument) -> [String: InlineImage] {
        var result: [String: InlineImage] = [:]
        for block in document.body {
            guard case .paragraph(let paragraph) = block else { continue }
            for inline in paragraph.inlines {
                if case .image(let image) = inline.content, image.object == nil { result[image.pagesPictureKey] = image }
            }
        }
        return result
    }

    struct GridEdit {
        let model: UInt64
        let rows: [Int?]
        let columns: [Int?]
        let widths: [Int]
        let headerRows, headerColumns, footerRows: Int
        var headerOnly = false
        var merges: [Merge]?
        var cleared: Set<PagesNumbers.Position> = []
        var formulas: PagesNumbers.Relocation?
        var additions: [PagesNumbers.Position: Decimal] = [:]
        var converted: Set<PagesNumbers.Position> = []
        var emptied: Set<PagesNumbers.Position> = []
        var currencies: Set<PagesNumbers.Position> = []
        var strings: [UUID: String] = [:]
        var fills: [UUID: UInt64] = [:]
    }

    struct CellEdits {
        var grid: GridEdit?
        var inputs: [PagesNumbers.Position: Decimal] = [:]
        var rich: [UInt64: [Block]] = [:]
        var numbers: [(PagesNumbers.Cell, [UInt8])] = []
        var strings: [(PagesBody.StringCell, String)] = []
    }

    private static func canWriteLink(_ link: Hyperlink?, body: PagesBody) -> Bool {
        guard let link else { return true }
        guard link.anchor == nil, let id = link.relationshipID else { return false }
        if body.links[id] != nil { return true }
        guard let url = link.url, let scheme = url.scheme?.lowercased() else { return false }
        return ["https", "http", "mailto", "tel"].contains(scheme)
    }

    static func cellEdits(_ table: Table, original: Table, body: PagesBody, projected: Bool = false) -> CellEdits? {
        var edits = CellEdits()
        if table == original { return edits }
        if !projected && zip(table.rows, original.rows).contains(where: { row, old in
            row.cells.count != old.cells.count || zip(row.cells, old.cells).contains {
                $0.gridSpan != $1.gridSpan || $0.verticalMerge != $1.verticalMerge
            }
        }) { return gridEdits(table, original: original, body: body) }
        if table.gridColumns != original.gridColumns || table.rows.map(\.id) != original.rows.map(\.id)
            || table.rows.map(\.isHeader) != original.rows.map(\.isHeader)
            || table.rows.first?.cells.map(\.id) != original.rows.first?.cells.map(\.id) {
            return gridEdits(table, original: original, body: body)
        }
        let numbers = body.numberTables[table.id]
        var values: [PagesNumbers.Position: Decimal] = [:]
        var textChanges: [PagesNumbers.Position: String] = [:]
        var comparable = table
        guard table.rows.count == original.rows.count else { return nil }
        for row in table.rows.indices {
            let cells = table.rows[row].cells
            let old = original.rows[row].cells
            guard cells.count == old.count else { return nil }
            let starts = TableEditing.gridStarts(of: table.rows[row])
            for column in cells.indices where cells[column].blocks != old[column].blocks {
                let cell = cells[column]
                guard cell.verticalMerge != .continue, !cell.blocks.isEmpty else { return nil }
                comparable.rows[row].cells[column].blocks = old[column].blocks
                if body.unresolvedFormulaTables.contains(table.id), old[column].plainText != cell.plainText { return nil }
                let address = PagesNumbers.Position(row: row, column: starts[column])
                if !projected, let numbers, cell.plainText != old[column].plainText,
                   numbers.blanks[address] != nil || (cell.plainText.isEmpty && numbers.positions[cell.id] != nil) {
                    return gridEdits(table, original: original, body: body)
                }
                if numbers?.definitions.isEmpty == false, let before = numbers?.text[address], before != cell.plainText {
                    textChanges[address] = cell.plainText
                }
                if body.stringCells[cell.id] != nil || numbers?.positions[cell.id] != nil {
                    guard cell.blocks.count == 1, case .paragraph(var paragraph) = cell.blocks[0],
                          case .paragraph(let before) = old[column].blocks.first, let run = before.inlines.first else { return nil }
                    var text = ""
                    for var inline in paragraph.inlines {
                        guard case .text(let value) = inline.content else { return nil }
                        inline.content = run.content
                        guard inline == run else { return nil }
                        text += value
                    }
                    paragraph.inlines = before.inlines
                    paragraph.id = before.id
                    guard paragraph == before else { return nil }
                    if let source = body.stringCells[cell.id] {
                        if !projected, old[column].plainText.isEmpty, numbers?.definitions.isEmpty == false, body.resizableTables[table.id] != nil,
                           PagesNumbers.insertedNumber(text) != nil {
                            return gridEdits(table, original: original, body: body)
                        }
                        edits.strings.append((source, text))
                    } else {
                        guard let numbers, let position = numbers.positions[cell.id],
                              let value = numbers.parse(text, at: position) else { return nil }
                        values[position] = value
                    }
                    continue
                }
                guard let storage = body.cellStorage[cell.id], edits.rich[storage] == nil else { return nil }
                for block in cell.blocks + old[column].blocks {
                    guard case .paragraph(let paragraph) = block, paragraph.section == nil else { return nil }
                    for inline in paragraph.inlines {
                        guard canWriteLink(inline.hyperlink, body: body), inline.revision == nil else { return nil }
                        switch inline.content {
                        case .text, .tab, .lineBreak: break
                        default: return nil
                        }
                    }
                }
                edits.rich[storage] = cell.blocks
            }
        }
        if !values.isEmpty || !textChanges.isEmpty {
            guard let updates = numbers?.updates(values, textChanges: textChanges) else { return nil }
            edits.inputs = values
            edits.numbers = updates
        }
        return comparable == original ? edits : nil
    }

    private static func gridEdits(_ table: Table, original: Table, body: PagesBody) -> CellEdits? {
        guard let id = body.resizableTables[table.id], let regions = body.tableRegions[table.id], !original.rows.isEmpty,
              !table.rows.isEmpty, !table.gridColumns.isEmpty, table.gridColumns.count <= 255,
              table.rows.count <= 100_000 / table.gridColumns.count,
              (table.rows.count - 1) / 256 == (original.rows.count - 1) / 256 || body.retileableTables.contains(table.id),
              table.gridColumns.allSatisfy({ (1...1_000_000).contains($0) }),
              let merges = mergeRanges(table), let oldMerges = mergeRanges(original) else { return nil }
        var oldRows: [UUID: Int] = [:]
        for (index, row) in original.rows.enumerated() {
            guard oldRows.updateValue(index, forKey: row.id) == nil else { return nil }
        }
        let rows = table.rows.map { oldRows[$0.id] }
        func ordered(_ positions: [Int?]) -> Bool {
            let retained = positions.compactMap { $0 }
            return !retained.isEmpty && zip(retained, retained.dropFirst()).allSatisfy { $0 < $1 }
        }
        guard ordered(rows) else { return nil }
        var columns = Array<Int?>(repeating: nil, count: table.gridColumns.count)
        let oldStarts = original.rows.map(TableEditing.gridStarts)
        let starts = table.rows.map(TableEditing.gridStarts)
        for (r, source) in rows.enumerated() {
            guard let source else { continue }
            let old = original.rows[source]
            for (index, cell) in table.rows[r].cells.enumerated() {
                guard let j = old.cells.firstIndex(where: { $0.id == cell.id }) else { continue }
                let c = starts[r][index]
                let previous = oldStarts[source][j]
                if let existing = columns[c], existing != previous { return nil }
                columns[c] = previous
            }
        }
        if table.gridColumns == original.gridColumns, !oldMerges.isEmpty || !merges.isEmpty {
            for c in columns.indices where columns[c] == nil { columns[c] = c }
        }
        guard ordered(columns) else { return nil }
        let headers = table.rows.prefix(while: \.isHeader).count
        let headerColumns = columns.lastIndex { $0.map { $0 < regions.headerColumns } ?? false }.map { $0 + 1 } ?? 0
        let footerStart = rows.firstIndex { $0.map { $0 >= original.rows.count - regions.footerRows } ?? false } ?? rows.count
        let footers = rows.count - footerStart
        guard headers <= 5, footers <= 5, headers < footerStart, headerColumns <= 5, headerColumns < columns.count,
              !table.rows.dropFirst(headers).contains(where: \.isHeader),
              !merges.contains(where: { merge in
                  (merge.left < headerColumns && merge.right >= headerColumns) ||
                  (merge.top < headers && merge.bottom >= headers) ||
                  (merge.top < footerStart && merge.bottom >= footerStart)
              }) else { return nil }
        var edit = GridEdit(model: id, rows: rows, columns: columns, widths: table.gridColumns,
                            headerRows: headers, headerColumns: headerColumns, footerRows: footers)
        edit.headerOnly = table.gridColumns == original.gridColumns && rows.count == original.rows.count && !rows.contains(nil) && !columns.contains(nil)
        if merges != oldMerges {
            guard body.mergeableTables.contains(table.id) else { return nil }
            edit.merges = merges
            edit.headerOnly = false
        }
        let calculated = body.numberTables[table.id]?.definitions.isEmpty == false
        var textChanges: [PagesNumbers.Position: String] = [:]
        var projected = table
        projected.rows = original.rows
        projected.gridColumns = original.gridColumns
        for (r, row) in table.rows.enumerated() {
            var kept = row
            kept.cells = rows[r].map { original.rows[$0].cells } ?? []
            for (index, cell) in row.cells.enumerated() {
                let c = starts[r][index]
                if calculated {
                    let old = rows[r].flatMap { i in columns[c].map { PagesNumbers.Position(row: i, column: $0) } }
                    if old == nil || old.flatMap({ body.numberTables[table.id]?.text[$0] }) != nil {
                        textChanges[.init(row: r, column: c)] = cell.plainText
                    }
                }
                if let i = rows[r] {
                    for k in c..<(c + cell.gridSpan) {
                        guard let old = columns[k] else { continue }
                        let j = oldStarts[i].firstIndex(of: old)
                        let covered = k != c || cell.verticalMerge == .continue
                        let wasCovered = j.map { original.rows[i].cells[$0].verticalMerge == .continue } ?? true
                        if covered != wasCovered {
                            guard body.numberTables[table.id]?.cells[.init(row: i, column: old)] == nil else { return nil }
                            edit.cleared.insert(.init(row: i, column: old))
                            if covered { textChanges[.init(row: r, column: k)] = "" }
                        }
                    }
                }
                if cell.verticalMerge == .continue {
                    guard cell.plainText.isEmpty else { return nil }
                    continue
                }
                if let i = rows[r], let old = columns[c], let j = oldStarts[i].firstIndex(of: old),
                   original.rows[i].cells[j].verticalMerge != .continue {
                    let before = original.rows[i].cells[j]
                    guard cell.id == before.id else { return nil }
                    var copy = cell
                    copy.gridSpan = before.gridSpan
                    copy.verticalMerge = before.verticalMerge
                    copy.preservedPropertiesXML = before.preservedPropertiesXML
                    let source = PagesNumbers.Position(row: i, column: old)
                    let target = PagesNumbers.Position(row: r, column: c)
                    let numbers = body.numberTables[table.id]
                    let blank = numbers?.blanks[source]
                    let clearing = numbers?.positions[cell.id] == source && cell.plainText.isEmpty
                    let converted = calculated && body.stringCells[cell.id] != nil && before.plainText.isEmpty
                        ? PagesNumbers.insertedNumber(cell.plainText) : nil
                    if before.plainText != cell.plainText, clearing || blank != nil || converted != nil {
                        guard cell.blocks.count == 1, case .paragraph(var paragraph) = cell.blocks[0],
                              case .paragraph(let original) = before.blocks.first,
                              paragraph.inlines.allSatisfy({ inline in
                                  guard case .text = inline.content else { return false }
                                  guard let run = original.inlines.first else { return inline == Inline(inline.content) }
                                  var check = inline
                                  check.content = run.content
                                  return check == run
                              }) else { return nil }
                        paragraph.id = original.id
                        paragraph.inlines = original.inlines
                        guard paragraph == original else { return nil }
                        edit.headerOnly = false
                        if clearing {
                            guard numbers?.cells[source]?.formula == nil else { return nil }
                            edit.emptied.insert(target)
                        } else if let converted {
                            edit.additions[target] = converted
                            edit.converted.insert(source)
                        } else if let value = numbers?.parse(cell.plainText, at: source), PagesNumbers.encode(value) != nil {
                            edit.additions[target] = value
                            if blank?.kind == .currency { edit.currencies.insert(target) }
                        } else {
                            guard blank?.kind == .automatic else { return nil }
                            edit.strings[cell.id] = cell.plainText
                        }
                        copy.blocks = before.blocks
                    }
                    kept.cells[j] = copy
                } else {
                    guard cell.blocks.count == 1, case .paragraph(var paragraph) = cell.blocks[0] else { return nil }
                    var text = ""
                    for run in paragraph.inlines {
                        guard case .text(let value) = run.content, run == Inline(.text(value)) else { return nil }
                        text += value
                    }
                    paragraph.inlines = []
                    var empty = Paragraph()
                    empty.id = paragraph.id
                    var plain = TableCell(blocks: cell.blocks)
                    plain.id = cell.id
                    plain.gridSpan = cell.gridSpan
                    plain.verticalMerge = cell.verticalMerge
                    let region = r < headers ? 0 : c < headerColumns ? 1 : r >= footerStart ? 2 : 3
                    if cell.shadingHex != regions.fills[region] {
                        let key = body.tableFills[table.id]?[cell.shadingHex ?? ""]
                        guard key != nil || cell.shadingHex == nil else { return nil }
                        edit.fills[cell.id] = key
                    }
                    plain.shadingHex = cell.shadingHex
                    plain.preservedPropertiesXML = cell.preservedPropertiesXML
                    guard paragraph == empty, cell == plain else { return nil }
                    if calculated, let value = PagesNumbers.insertedNumber(text) {
                        edit.additions[.init(row: r, column: c)] = value
                    } else {
                        edit.strings[cell.id] = text
                    }
                }
            }
            let previous = rows[r].map { original.rows[$0] } ?? TableRow(id: kept.id, cells: [])
            if kept.isHeader != previous.isHeader {
                kept.isHeader = previous.isHeader
                kept.preservedPropertiesXML = previous.preservedPropertiesXML
            }
            if let i = rows[r] { projected.rows[i] = kept }
            else if kept != previous { return nil }
        }
        guard var result = cellEdits(projected, original: original, body: body, projected: true) else { return nil }
        if !edit.headerOnly, let numbers = body.numberTables[table.id], !numbers.definitions.isEmpty {
            guard let moved = numbers.relocate(rows: rows, columns: columns, changes: result.inputs, additions: edit.additions,
                                                textChanges: textChanges, emptied: edit.emptied) else { return nil }
            edit.formulas = moved
            result.numbers = moved.values
        }
        result.grid = edit
        return result
    }

    fileprivate static var setupFields: [(Int, WritableKeyPath<PageSetup, Int>)] {
        [(30, \.width), (31, \.height), (32, \.marginLeft), (33, \.marginRight), (34, \.marginTop),
         (35, \.marginBottom), (36, \.headerDistance), (37, \.footerDistance)]
    }

    private static func canSaveSetup(_ document: WordDocument, over original: WordDocument) -> Bool {
        var setup = document.pageSetup
        guard setup.width > 0, setup.height > 0, document.evenAndOddHeaders == original.evenAndOddHeaders else { return false }
        for (_, key) in setupFields { setup[keyPath: key] = original.pageSetup[keyPath: key] }
        setup.pageNumberStart = original.pageSetup.pageNumberStart
        return setup == original.pageSetup && numberingChanges(document, over: original) != nil
    }

    fileprivate static func numberingChanges(_ document: WordDocument, over original: WordDocument) -> [(UInt64, Int?)]? {
        func sections(_ source: WordDocument) -> [(UUID?, Int?)] {
            source.body.compactMap { block -> (UUID?, Int?)? in
                guard case .paragraph(let paragraph) = block, let setup = paragraph.section else { return nil }
                return (paragraph.id, setup.pageNumberStart)
            } + [(nil, source.pageSetup.pageNumberStart)]
        }
        let before = sections(original)
        let after = sections(document)
        guard before.count == after.count else { return nil }
        let ids = document.pagesSource?.body?.sectionIDs ?? []
        var changes: [(UInt64, Int?)] = []
        for index in after.indices {
            guard before[index].0 == after[index].0 else { return nil }
            let start = after[index].1
            if start == before[index].1 { continue }
            guard ids.count == after.count, let id = ids[index], ids.firstIndex(of: id) == ids.lastIndex(of: id),
                  (0...9999).contains(start ?? 0) else { return nil }
            changes.append((id, start))
        }
        return changes
    }

    /// Whether a document has changes saving it as a Pages document would
    /// not keep: to its tables, new pictures or notes, headers and footers,
    /// sections or comments, or formatting Pages has no place for.
    public static func hasUnsavableChanges(_ document: WordDocument) -> Bool {
        guard let body = document.pagesSource?.body, let original = body.original?.document else { return false }
        let boxes = original.pagesBoxes
        let picturesBefore = pictures(original)
        func normalized(_ image: InlineImage) -> InlineImage {
            if let id = image.pagesTextStorage, let before = boxes[id] {
                return PagesTextBoxes.normalized(image, original: before)
            }
            guard body.pictureObjects[image.pagesPictureKey] != nil, let before = picturesBefore[image.pagesPictureKey] else { return image }
            var result = image
            if let key = image.pagesOriginalPicture, body.replaceablePictures.contains(key),
               document.package.addedMedia[image.relationshipID] != nil {
                result.relationshipID = key
                result.pagesOriginalPicture = nil
            }
            if image.crop.isValid && body.croppablePictures.contains(image.pagesPictureKey) {
                result.crop = before.crop
            }
            result.width = before.width
            result.height = before.height
            result.rotation = before.rotation
            result.altText = before.altText
            result.isEdited = before.isEdited
            if image.clickRelationshipID == nil || image.clickRelationshipID.flatMap({ document.package.addedLinks[$0] }) != nil {
                result.clickRelationshipID = before.clickRelationshipID
                result.clickLinkEdited = before.clickLinkEdited
            }
            if before.isFloating {
                result.horizontalOffset = before.horizontalOffset
                result.verticalOffset = before.verticalOffset
            }
            return result
        }
        guard canSaveSetup(document, over: original) else { return true }
        if body.isPageLayout {
            guard document.body.count == original.body.count,
                  document.headerFooters == original.headerFooters, document.notes == original.notes,
                  document.comments == original.comments, document.editedProperties.isEmpty,
                  document.trackRevisions == original.trackRevisions else { return true }
            for (current, old) in zip(document.body, original.body) where current != old {
                switch (current, old) {
                case (.paragraph(var paragraph), .paragraph(let before)):
                    for index in paragraph.inlines.indices {
                        if case .image(let image) = paragraph.inlines[index].content {
                            paragraph.inlines[index].content = .image(normalized(image))
                        }
                    }
                    if paragraph != before { return true }
                case (.table(let table), .table(let before)):
                    if cellEdits(table, original: before, body: body) == nil { return true }
                default: return true
                }
            }
            return false
        }
        if document.pagesMarginChanges() == nil { return true }
        let notes = Dictionary(original.notes.map { ($0.key, $0.text) }, uniquingKeysWith: { first, _ in first }) as [String: String]
        for note in document.notes where notes[note.key] != note.text {
            if note.kind != .footnote || body.notes[note.id] == nil || notes[note.key] == nil { return true }
        }
        if document.comments != original.comments && !canWriteComments(document, body: body) { return true }
        var originalBlocks: [UUID: Block] = [:]
        var images: [String: InlineImage] = [:]
        // Compare placed objects after accounting for the edits written separately.
        var kept: [InlineImage] = []
        var keptNow: [InlineImage] = []
        var revisions = Set<Revision>()
        for block in original.body {
            originalBlocks[block.id] = block
            for inline in block.paragraphs.flatMap(\.inlines) {
                if case .image(let image) = inline.content {
                    if body.images[image.relationshipID] == nil { kept.append(image) } else { images[image.relationshipID] = image }
                }
                if let revision = inline.revision { revisions.insert(revision) }
            }
            if let revision = block.paragraphs.first?.markRevision { revisions.insert(revision) }
        }
        var openBookmark: String?
        var pointAtCaret = false
        var atStart = false
        let headings: [String?] = [ParagraphStyleChoice.heading1, .heading2, .heading3].map(\.defaultID)
        let styleIDs = Set<String?>([nil, document.styles.defaultParagraphStyleID, "Normal"] + headings)
        for block in document.body {
            switch block {
            case .table(let table):
                guard case .table(let was) = originalBlocks[table.id],
                      cellEdits(table, original: was, body: body) != nil else { return true }
            case .preserved:
                return true
            case .paragraph(let paragraph):
                pointAtCaret = false
                atStart = false
                let was: Paragraph? = if case .paragraph(let was) = originalBlocks[paragraph.id] { was } else { nil }
                var section = paragraph.section
                section?.pageNumberStart = was?.section?.pageNumberStart
                if section != was?.section { return true }
                if Fields.fields(in: paragraph.inlines).contains(where: {
                    guard let command = Fields.words($0.code).first else { return true }
                    return !["PAGE", "NUMPAGES"].contains(command.uppercased())
                }) { return true }
                let properties = paragraph.properties
                if properties.borders != nil || properties.dropCap != nil || !styleIDs.contains(properties.styleID) {
                    return true
                }
                // A list made in Libretto takes a list style of Pages' of the same kind, if there is one.
                if let list = properties.list, list.numberingID != 0, body.lists[list.numberingID] == nil {
                    let kind = document.numbering.kind(of: list.numberingID)
                    if !body.lists.keys.contains(where: { original.numbering.kind(of: $0) == kind }) { return true }
                }
                if let revision = paragraph.markRevision, !revisions.contains(revision) { return true }
                for inline in paragraph.inlines {
                    if let revision = inline.revision, !revisions.contains(revision) { return true }
                    if let marker = BookmarkAnchors.marker(inline) {
                        guard !body.hasOpaqueBookmarks else { return true }
                        if marker.isStart {
                            guard openBookmark == nil, !pointAtCaret, marker.name != nil else { return true }
                            openBookmark = marker.id
                            atStart = true
                        } else {
                            guard openBookmark == marker.id else { return true }
                            openBookmark = nil
                            pointAtCaret = atStart
                        }
                    } else if !inline.content.isMarker {
                        pointAtCaret = false
                        atStart = false
                    }
                    if !canWriteLink(inline.hyperlink, body: body) { return true }
                    let style = inline.format.style
                    if style.highlight != nil || style.characterSpacing != nil || style.characterStyleID != nil
                        || style.outline == true || style.shadow == true || style.emboss == true || style.imprint == true {
                        return true
                    }
                    switch inline.content {
                    case .image(let current):
                        let image = normalized(current)
                        let id = image.relationshipID
                        if body.images[id] == nil { keptNow.append(image) }
                        else if images[id] != image { return true }
                    case .note(let reference):
                        if body.notes[reference.id] == nil { return true }
                    default:
                        break
                    }
                }
            }
        }
        return openBookmark != nil || keptNow != kept
    }

    fileprivate static func canWriteComments(_ document: WordDocument, body: PagesBody) -> Bool {
        guard body.authorStorage != nil, body.storage != nil else { return false }
        var roots: Set<String> = []
        var parents: Set<String> = []
        var ids: Set<String> = []
        for comment in document.comments {
            guard ids.insert(comment.id).inserted, !comment.isDone, comment.paragraphs.isEmpty else { return false }
            if comment.parentParaID == nil {
                roots.insert(comment.id)
                if let key = comment.paraID, !parents.insert(key).inserted { return false }
            }
        }
        guard document.comments.allSatisfy({ $0.parentParaID.map(parents.contains) ?? true }) else { return false }
        var active: String?
        var hasText = false
        var closed: Set<String> = []
        for block in document.body {
            guard case .paragraph(let paragraph) = block else {
                if active != nil { return false }
                continue
            }
            for inline in paragraph.inlines {
                if let marker = CommentAnchors.marker(inline) {
                    guard roots.contains(marker.id) else { continue }
                    if marker.kind == "commentRangeStart" {
                        guard active == nil, !closed.contains(marker.id) else { return false }
                        active = marker.id
                        hasText = false
                    } else if marker.kind == "commentRangeEnd" {
                        guard active == marker.id, hasText else { return false }
                        closed.insert(marker.id)
                        active = nil
                    }
                } else if case .text(let value) = inline.content, !value.isEmpty { hasText = true }
            }
        }
        return active == nil && closed == roots
    }

    /// Whether a file is one of the package's previews, which show the document as it was.
    public static func isPreview(_ path: String) -> Bool {
        (!path.contains("/") && path.hasPrefix("preview")) || path.hasPrefix("QuickLook/")
    }
}

// MARK: - Text alignment

/// Which units of a text were kept in another, made from it by editing.
public enum PagesTextAlignment: Sendable {
    /// For each of `new`'s units, the index in `old` of the one it is, if it
    /// was kept. Lines are matched first, then units within the lines
    /// between them, so a long text with a few edits is aligned quickly.
    public static func matches(old: [Int], new: [Int], isBreak: (Int) -> Bool) -> [Int?] {
        var result = [Int?](repeating: nil, count: new.count)
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] {
            result[prefix] = prefix
            prefix += 1
        }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            result[new.count - 1 - suffix] = old.count - 1 - suffix
            suffix += 1
        }
        let oldLines = lines(old, in: prefix..<(old.count - suffix), isBreak: isBreak)
        let newLines = lines(new, in: prefix..<(new.count - suffix), isBreak: isBreak)
        var oldStart = prefix
        var newStart = prefix
        func matchUnits(upTo oldEnd: Int, _ newEnd: Int) {
            let oldGap = Array(old[oldStart..<oldEnd])
            let newGap = Array(new[newStart..<newEnd])
            // A wholesale rewrite keeps nothing rather than take long to say so.
            guard !oldGap.isEmpty, !newGap.isEmpty, oldGap.count * newGap.count <= 25_000_000 else { return }
            for (oldIndex, newIndex) in pairs(oldGap, newGap) { result[newStart + newIndex] = oldStart + oldIndex }
        }
        for (oldLine, newLine) in pairs(oldLines.map { Array(old[$0]) }, newLines.map { Array(new[$0]) }) {
            matchUnits(upTo: oldLines[oldLine].lowerBound, newLines[newLine].lowerBound)
            for offset in 0..<oldLines[oldLine].count {
                result[newLines[newLine].lowerBound + offset] = oldLines[oldLine].lowerBound + offset
            }
            oldStart = oldLines[oldLine].upperBound
            newStart = newLines[newLine].upperBound
        }
        matchUnits(upTo: old.count - suffix, new.count - suffix)
        return result
    }

    /// The ranges of a text's lines, each with the break that ends it.
    private static func lines(_ text: [Int], in range: Range<Int>, isBreak: (Int) -> Bool) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        var start = range.lowerBound
        for index in range where isBreak(text[index]) {
            lines.append(start..<(index + 1))
            start = index + 1
        }
        if start < range.upperBound { lines.append(start..<range.upperBound) }
        return lines
    }

    /// The elements two sequences have in common, in order, by their indices.
    private static func pairs<Element: Hashable>(_ old: [Element], _ new: [Element]) -> [(Int, Int)] {
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var pairs: [(Int, Int)] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < old.count, newIndex < new.count {
            if removed.contains(oldIndex) {
                oldIndex += 1
            } else if inserted.contains(newIndex) {
                newIndex += 1
            } else {
                pairs.append((oldIndex, newIndex))
                oldIndex += 1
                newIndex += 1
            }
        }
        return pairs
    }
}

// MARK: - Attribute tables

/// A `TSWP.ObjectAttributeTable`'s entries: objects that apply from a character index on.
private struct ObjectEntries {
    var entries: [(index: Int, object: UInt64?)]

    init(_ message: ProtoMessage?) {
        entries = (message?.messages(1) ?? []).map { (Int(clamping: $0.uint(1)), $0.reference(2)) }
    }

    init(_ entries: [(index: Int, object: UInt64?)]) {
        self.entries = entries
    }

    var objects: [UInt64] { entries.compactMap(\.object) }

    /// The object of the entry in effect at `index`; an entry with none means none.
    func object(at index: Int) -> UInt64? {
        entry(at: index).flatMap { entries[$0].object }
    }

    /// The object in effect at `index`, where an entry with none carries on the one before.
    func inheritedObject(at index: Int) -> UInt64? {
        guard let last = entry(at: index) else { return nil }
        return entries[...last].reversed().lazy.compactMap(\.object).first
    }

    func entry(at index: Int) -> Int? {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].index <= index { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    var message: ProtoMessage {
        var table = ProtoMessage()
        for entry in entries {
            var attribute = ProtoMessage()
            attribute.append(1, .varint(UInt64(entry.index)))
            if let object = entry.object { attribute.append(2, message: .reference(object)) }
            table.append(1, message: attribute)
        }
        return table
    }
}

/// The entries of a table whose values are not objects: a
/// `TSWP.ParaDataAttributeTable`'s pairs, or a `TSWP.StringAttributeTable`'s strings.
private struct ValueEntries<Value: Equatable> {
    var entries: [(index: Int, value: Value)]

    func value(at index: Int) -> Value? {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].index <= index { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : entries[low - 1].value
    }
}

/// The entries for values, one for each unit of text: one at the start,
/// then one wherever the value changes.
private func runs<Value: Equatable>(_ values: [Value]) -> [(index: Int, object: Value)] {
    var result: [(index: Int, object: Value)] = []
    for (index, value) in values.enumerated() where index == 0 || result.last?.object != value {
        result.append((index, value))
    }
    return result
}

// MARK: - Writing the body

private struct PagesBodyWriter {
    private var files: [String: Data]
    private let document: WordDocument
    private let body: PagesBody
    private let archive: IWorkArchive
    /// Reads styles as the reader does, to tell what text in them looks like.
    private var converter: PagesConverter
    /// The archives being changed, by their path.
    private var archives: [String: IWorkArchiveFile] = [:]
    private var lastIdentifier: UInt64
    private var bookmarkChanged = false
    private var commentsChanged: Bool { body.original.map { document.comments != $0.document.comments } ?? false }
    private let stylesheet: UInt64?

    /// Styles made for this save: their type, message, and the style each is a variation of.
    private var madeStyles: [(identifier: UInt64, type: UInt32, message: ProtoMessage, parent: UInt64)] = []
    private var madeParagraphStyles: [[UInt8]: UInt64] = [:]
    private var madeCharacterStyles: [[UInt8]: UInt64] = [:]
    /// What a paragraph in each made paragraph style looks like, and the style it varies.
    private var madeParagraphLooks: [UInt64: (parent: UInt64, properties: ParagraphProperties)] = [:]
    /// The properties each made character style sets.
    private var madeCharacterProperties: [UInt64: PagesCharacterProperties] = [:]
    /// The style found for text that is to look a way, in a paragraph style.
    private var foundCharacterStyles: [CharacterKey: UInt64?] = [:]
    private var foundParagraphStyles: [ParagraphKey: UInt64?] = [:]

    private struct CharacterKey: Hashable {
        var paragraphStyle: UInt64?
        var style: RunStyle
    }

    private struct ParagraphKey: Hashable {
        var properties: ParagraphProperties
        var isListed: Bool
    }

    init(files: [String: Data], document: WordDocument, body: PagesBody) throws {
        self.files = files
        self.document = document
        self.body = body
        archive = try IWorkArchive(files: files)
        converter = PagesConverter(archive: archive)
        if let id = body.storage {
            guard let storage = archive[id], storage.type == PagesReader.Types.storage else {
                throw IWorkError.notAnIWorkDocument
            }
            stylesheet = storage.message.reference(2)
        } else {
            guard body.isPageLayout else { throw IWorkError.notAnIWorkDocument }
            stylesheet = nil
        }
        let metadata = archive.objects(ofType: Self.packageMetadataType).first?.object.message.uint(1) ?? 0
        lastIdentifier = max(metadata, archive.objects.keys.max() ?? 0)
    }

    private static let packageMetadataType: UInt32 = 11006

    /// The package's files with the document's edits saved into them; as
    /// they were, if there are none to save.
    mutating func write() throws -> [String: Data] {
        let storage = archive[body.storage]?.message
        var written = storage
        if !body.isPageLayout, let storage, let id = body.storage {
            written = try writeStorage(storage, id: id)
        }
        let pageSetupChanged = try writePageSetup()
        let boxesChanged = try writeTextBoxes()
        let notesChanged = try writeNotes()
        let picturesChanged = try writePictures()
        let cellsChanged = try writeCells()
        let margins = document.pagesMarginChanges() ?? [:]
        for (id, storage) in margins { try replacePreservingReferences(id, storage) }
        guard commentsChanged || bookmarkChanged || written?.encoded != storage?.encoded || pageSetupChanged || notesChanged || picturesChanged || cellsChanged || boxesChanged || !margins.isEmpty else { return files }
        if !body.isPageLayout, let id = body.storage, let storage, let written {
            try replace(id, with: written, references: references(of: written, replacing: storage, id: id))
        }
        try registerMadeStyles()
        let retired = Dictionary(grouping: Set(body.links.values).union(body.bookmarks)) { archive.locations[$0] }
        for (path, ids) in retired {
            if let path, archives[path] != nil { try removeUnused(Set(ids), in: path) }
        }
        if commentsChanged, let original = body.original?.document {
            let roots = original.comments.filter { $0.parentParaID == nil }.compactMap { body.commentRecords[$0.id] }
            let replies = original.comments.filter { $0.parentParaID != nil }.compactMap { body.commentRecords[$0.id] }
            let retained = Set(document.comments.map(\.id))
            let removed = Set(body.commentRecords.filter { !retained.contains($0.key) }.values)
            let highlights = body.comments.filter { !retained.contains($0.value) }.keys
            for ids in [Array(highlights), roots.filter(removed.contains), replies.filter(removed.contains)] {
                for (path, keys) in Dictionary(grouping: ids, by: { archive.locations[$0] }) {
                    if let path { try removeUnused(Set(keys), in: path) }
                }
            }
        }
        for (path, file) in archives { files[path] = file.data }
        return files.filter { !PagesWriter.isPreview($0.key) }
    }

    private mutating func writeTextBoxes() throws -> Bool {
        guard let original = body.original?.document else { return false }
        let originals = original.pagesBoxes
        var changed = false
        for (id, image) in document.pagesBoxes {
            guard case .shape(let shape) = image.object, case .shape(let before) = originals[id]?.object,
                  shape.text != before.text, let storage = archive[id]?.message else { continue }
            let written = try PagesTextBoxes.writing(shape, over: before, storage: storage)
            try replacePreservingReferences(id, written)
            changed = true
        }
        return changed
    }

    private mutating func writeCells() throws -> Bool {
        guard let original = body.original?.document, !body.cellStorage.isEmpty || !body.stringCells.isEmpty || !body.numberTables.isEmpty || !body.resizableTables.isEmpty else { return false }
        var tables: [UUID: Table] = [:]
        for case .table(let table) in original.body { tables[table.id] = table }
        var changed = false
        var strings: [(PagesBody.StringCell, String)] = []
        var patches: [UInt64: [CellPatch]] = [:]
        var grids: [(PagesWriter.GridEdit, Table)] = []
        for case .table(let table) in document.body {
            guard let was = tables[table.id], let edits = PagesWriter.cellEdits(table, original: was, body: body) else { continue }
            if let grid = edits.grid {
                grids.append((grid, table))
                for (cell, key) in grid.formulas?.keys ?? [] {
                    var buffer = ProtoWriter()
                    buffer.littleEndian(key, count: 4)
                    patches[cell.tile, default: []].append(CellPatch(row: cell.row, field: 6, offset: cell.keyOffset, bytes: buffer.bytes))
                }
            }
            strings += edits.strings
            for (cell, bytes) in edits.numbers {
                patches[cell.tile, default: []].append(CellPatch(row: cell.row, field: 6, offset: cell.offset, bytes: bytes))
            }
            for id in edits.rich.keys.sorted() {
                guard let storage = archive[id]?.message, let blocks = edits.rich[id] else { throw IWorkError.notAnIWorkDocument }
                let written = try writeStorage(storage, id: id, blocks: blocks)
                let links = try references(of: written, replacing: storage, id: id)
                try replace(id, with: written, references: links)
                changed = true
            }
        }
        try writeStrings(strings, patches: &patches)
        try writeTiles(patches)
        for (grid, table) in grids { try writeGrid(grid, table: table) }
        return changed || !strings.isEmpty || !patches.isEmpty || !grids.isEmpty
    }

    private struct CellPatch {
        let row: Int
        let field: Int
        let offset: Int
        let bytes: [UInt8]
    }

    private mutating func writeStrings(_ edits: [(PagesBody.StringCell, String)], patches: inout [UInt64: [CellPatch]]) throws {
        for (id, changes) in Dictionary(grouping: edits, by: { $0.0.list }) {
            guard var list = archive[id]?.message else { throw IWorkError.notAnIWorkDocument }
            var entries = list.messages(3)
            var indices: [UInt64: Int] = [:]
            var next = list.uint(2)
            for (i, entry) in entries.enumerated() {
                let key = entry.uint(1)
                guard key <= UInt32.max, indices[key] == nil else { throw IWorkError.notAnIWorkDocument }
                indices[key] = i
                next = max(next, key + 1)
            }
            for (cell, text) in changes {
                guard let index = indices[cell.key] else { throw IWorkError.notAnIWorkDocument }
                var entry = entries[index]
                let count = entry.uint(2)
                entry.set(3, .bytes(Array(text.utf8)[...]))
                if count == 1 {
                    entries[index] = entry
                } else {
                    guard count > 1, next < UInt32.max else { throw IWorkError.notAnIWorkDocument }
                    entries[index].set(2, .varint(count - 1))
                    entry.set(1, .varint(next))
                    entry.set(2, .varint(1))
                    entries.append(entry)
                    let bytes = (0..<4).map { UInt8(truncatingIfNeeded: next >> ($0 * 8)) }
                    for (field, offset) in cell.offsets {
                        patches[cell.tile, default: []].append(CellPatch(row: cell.row, field: field, offset: offset, bytes: bytes))
                    }
                    next += 1
                    list.set(2, .varint(next))
                }
            }
            list.replace(3, withMessages: entries)
            try replacePreservingReferences(id, list)
        }
    }

    private mutating func writeTiles(_ tiles: [UInt64: [CellPatch]]) throws {
        for (id, changes) in tiles {
            guard var tile = archive[id]?.message else { throw IWorkError.notAnIWorkDocument }
            var rows = tile.messages(5)
            for (index, cells) in Dictionary(grouping: changes, by: { $0.row }) {
                guard rows.indices.contains(index) else { throw IWorkError.notAnIWorkDocument }
                for (field, patches) in Dictionary(grouping: cells, by: { $0.field }) {
                    guard let original = rows[index].bytes(field) else { throw IWorkError.notAnIWorkDocument }
                    var bytes = Array(original)
                    for patch in patches {
                        let end = patch.offset + patch.bytes.count
                        guard end <= bytes.count else { throw IWorkError.notAnIWorkDocument }
                        bytes.replaceSubrange(patch.offset..<end, with: patch.bytes)
                    }
                    rows[index].set(field, .bytes(bytes[...]))
                }
            }
            tile.replace(5, withMessages: rows)
            try replacePreservingReferences(id, tile)
        }
    }

    private mutating func replacePreservingReferences(_ id: UInt64, _ message: ProtoMessage) throws {
        guard let path = archive.locations[id] else { throw IWorkError.notAnIWorkDocument }
        let refs = try file(at: path).references(id)
        try replace(id, with: message, references: refs)
    }

    private mutating func writePictures() throws -> Bool {
        guard let original = body.original?.document, !body.pictureObjects.isEmpty else { return false }
        let originals = PagesWriter.pictures(original)
        var changed = false
        for (key, picture) in PagesWriter.pictures(document) {
            guard let id = body.pictureObjects[key], let was = originals[key],
                  let item = archive[id], item.type == PagesReader.Types.image, let path = archive.locations[id],
                  var drawable = item.message.message(1) else { continue }
            var geometry = drawable.message(1) ?? ProtoMessage()
            let before = geometry.encoded
            func setPair(_ field: Int, _ x: Double, _ y: Double) {
                var pair = geometry.message(field) ?? ProtoMessage()
                pair.set(1, .fixed32(Float(x).bitPattern))
                pair.set(2, .fixed32(Float(y).bitPattern))
                geometry.set(field, message: pair)
            }
            let resized = picture.width != was.width || picture.height != was.height
            let recropped = picture.crop != was.crop && body.croppablePictures.contains(key) && picture.crop.isValid
            let crop = recropped ? picture.crop : was.crop
            let width = picture.width / (1 - crop.left - crop.right)
            let height = picture.height / (1 - crop.top - crop.bottom)
            var message = item.message
            var addedMask: UInt64?
            if resized || recropped {
                setPair(2, width, height)
                if recropped {
                    let mask = try writeCrop(picture, parent: id, path: path, existing: message.reference(5))
                    if !message.has(5) {
                        message.set(5, message: .reference(mask))
                        addedMask = mask
                    }
                } else if let mask = message.reference(5), archive[mask]?.type == PagesReader.Types.mask {
                    try scaleMask(mask, x: picture.width / was.width, y: picture.height / was.height)
                }
            }
            if picture.rotation != was.rotation {
                geometry.set(4, .fixed32(Float(-picture.rotation).bitPattern))
            }
            let moved = picture.horizontalOffset != was.horizontalOffset || picture.verticalOffset != was.verticalOffset
            if was.isFloating && (moved || recropped || (resized && !crop.isEmpty)) {
                setPair(1, picture.horizontalOffset - width * crop.left, picture.verticalOffset - height * crop.top)
            }
            if geometry.encoded != before { drawable.set(1, message: geometry) }
            if picture.altText != was.altText {
                if let text = picture.altText, !text.isEmpty { drawable.set(8, .bytes(Array(text.utf8)[...])) }
                else { drawable.remove(8) }
            }
            if picture.clickRelationshipID != was.clickRelationshipID {
                if let link = picture.clickRelationshipID, let address = document.package.addedLinks[link] {
                    drawable.set(4, .bytes(Array(address.utf8)[...]))
                } else { drawable.remove(4) }
            }
            var dataReferences: [UInt64]?
            if picture.pagesOriginalPicture != nil {
                let previous = PagesPicture.assets(in: message)
                guard let data = document.package.addedMedia[picture.relationshipID]?.data,
                      let media = PagesPicture(data) else { throw IWorkError.notAnIWorkDocument }
                let asset = try writeMedia(media, replacing: previous, object: id, path: path)
                for field in [10, 12, 13, 14, 15, 16, 17, 19] { message.remove(field) }
                message.set(11, message: .reference(asset))
                message.set(9, message: media.size)
                let header = try file(at: path).objects.first { $0.identifier == id }?.header
                let refs = header?.message(2)?.uints(6) ?? []
                dataReferences = refs.filter { !previous.contains($0) } + [asset]
            }
            guard recropped || dataReferences != nil || drawable.encoded != item.message.message(1)?.encoded else { continue }
            message.set(1, message: drawable)
            var file = try file(at: path)
            var references = file.references(id)
            if let addedMask { references.append(addedMask) }
            file.replace(id, with: message, references: references, dataReferences: dataReferences)
            archives[path] = file
            changed = true
        }
        return changed
    }

    private mutating func writeCrop(_ picture: InlineImage, parent: UInt64, path: String, existing: UInt64?) throws -> UInt64 {
        let crop = picture.crop
        var mask = archive[existing]?.message ?? ProtoMessage()
        var drawable = mask.message(1) ?? ProtoMessage()
        var frame = drawable.message(1) ?? ProtoMessage()
        func pair(_ x: Double, _ y: Double) -> ProtoMessage {
            var result = ProtoMessage()
            result.set(1, .fixed32(Float(x).bitPattern))
            result.set(2, .fixed32(Float(y).bitPattern))
            return result
        }
        frame.set(1, message: pair(picture.width * crop.left / (1 - crop.left - crop.right),
                                   picture.height * crop.top / (1 - crop.top - crop.bottom)))
        frame.set(2, message: pair(picture.width, picture.height))
        if existing == nil {
            frame.set(3, .varint(3))
            drawable.set(2, message: .reference(parent))
        }
        drawable.set(1, message: frame)
        mask.set(1, message: drawable)
        if let existing {
            try replacePreservingReferences(existing, mask)
            return existing
        }
        guard lastIdentifier < UInt64.max, let metadataID = archive.objects(ofType: Self.packageMetadataType).first?.identifier,
              let metadataPath = archive.locations[metadataID],
              var metadata = try file(at: metadataPath).message(metadataID) else { throw IWorkError.notAnIWorkDocument }
        let id = nextIdentifier()
        metadata.set(1, .varint(id))
        try replacePreservingReferences(metadataID, metadata)
        var file = try file(at: path)
        let type = UInt64(PagesReader.Types.mask)
        let version = file.version(ofType: type) ?? file.version(ofType: UInt64(PagesReader.Types.image)) ?? [1, 0, 5]
        file.append(id, type: type, version: version, message: mask, references: [parent])
        archives[path] = file
        return id
    }

    private mutating func scaleMask(_ id: UInt64, x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, x > 0, y > 0, var mask = archive[id]?.message,
              var drawable = mask.message(1), var geometry = drawable.message(1) else { throw IWorkError.notAnIWorkDocument }
        for key in [1, 2] {
            guard var pair = geometry.message(key) else { continue }
            if let a = pair.float(1) { pair.set(1, .fixed32(Float(a * x).bitPattern)) }
            if let b = pair.float(2) { pair.set(2, .fixed32(Float(b * y).bitPattern)) }
            geometry.set(key, message: pair)
        }
        drawable.set(1, message: geometry)
        mask.set(1, message: drawable)
        try replacePreservingReferences(id, mask)
    }

    private mutating func writeNotes() throws -> Bool {
        var changed = false
        for note in document.notes where note.kind == .footnote {
            guard let attachment = body.notes[note.id],
                  let id = archive[attachment]?.message.reference(2),
                  let storage = archive[id]?.message, let path = archive.locations[id],
                  converter.plainText(of: storage) != note.text else { continue }
            let codes = Array(storage.strings(3).joined().utf16)
            let prefix = codes.prefix { $0 < 32 && $0 != 9 || $0 == 0xFFFC }
            let suffix = codes.dropFirst(prefix.count).reversed().prefix { $0 == 10 || $0 == 0x2029 }
            let replacement = Array(prefix) + Array(note.text.utf16) + Array(suffix.reversed())
            var content = NewText()
            for code in replacement {
                content.units.append(Unit(code: code, key: code == 0x2029 ? 10 : Int(code), paragraph: 0))
            }
            let written = try writeStorage(storage, id: id, replacement: content)
            let references = try file(at: path).references(id)
            try replace(id, with: written, references: references)
            changed = true
        }
        return changed
    }

    // MARK: Archives

    private mutating func file(at path: String) throws -> IWorkArchiveFile {
        if let file = archives[path] { return file }
        guard let data = files[path] else { throw IWorkError.corrupt(path) }
        let file = try IWorkArchiveFile(data, name: path)
        archives[path] = file
        return file
    }

    private mutating func replace(_ identifier: UInt64, with message: ProtoMessage, references: [UInt64]) throws {
        guard let path = archive.locations[identifier] else { throw IWorkError.corrupt("object \(identifier)") }
        var file = try file(at: path)
        file.replace(identifier, with: message, references: references)
        archives[path] = file
    }

    /// The objects a rewritten storage refers to: those it did, less those
    /// only its tables did and no longer do, and those its tables now do.
    private func references(of written: ProtoMessage, replacing storage: ProtoMessage, id: UInt64) throws -> [UInt64] {
        guard let path = archive.locations[id], let data = files[path] else { return [] }
        let original = try archives[path]?.references(id) ?? IWorkArchiveFile(data, name: path).references(id)
        let before = Set(Self.tableReferences(storage))
        let after = Self.tableReferences(written)
        let kept = original.filter { !before.contains($0) || after.contains($0) }
        var seen = Set(kept)
        return kept + after.filter { seen.insert($0).inserted }
    }

    private static func tableReferences(_ storage: ProtoMessage) -> [UInt64] {
        var references: [UInt64] = []
        for number in 5...28 {
            for entry in storage.message(number)?.messages(1) ?? [] {
                if let object = entry.reference(2) { references.append(object) }
            }
        }
        return references
    }

    // MARK: The text

    /// One UTF-16 unit of the body's text as the document now has it.
    private struct Unit {
        var code: UInt16
        /// What it is told apart by: the unit, or what it stands for.
        var key: Int
        /// The Pages paragraph it is in.
        var paragraph: Int
        /// The inline it comes from, among the text's; `nil` for a
        /// paragraph's end, and for a table.
        var inline: Int?
        /// The object an attachment or a footnote stands for.
        var object: UInt64?
    }

    private struct NewText {
        var commentStarts: [String: Int] = [:]
        var commentEnds: [String: Int] = [:]
        var bookmarks: [(offset: Int, id: String, name: String?)] = []
        var units: [Unit] = []
        var inlines: [Inline] = []
        /// The paragraph each Pages paragraph is written from; `nil` for one that only holds a table.
        var paragraphs: [Paragraph?] = []
    }

    private static func attachmentKey(_ object: UInt64) -> Int { 1 << 40 | Int(truncatingIfNeeded: object) }
    private static func noteKey(_ object: UInt64) -> Int { 2 << 40 | Int(truncatingIfNeeded: object) }
    private static func fieldKey(countsPages: Bool) -> Int { 3 << 40 | (countsPages ? 1 : 0) }
    private static func isBreak(_ key: Int) -> Bool { key == 0x0A || key == 0x04 || key == 0x05 }

    /// The body's text from the document, as Pages keeps it: paragraphs
    /// ended by a break, pictures and tables as attachments, notes as their marks.
    private func newText(_ blocks: [Block]) -> NewText {
        var text = NewText()
        var owed: UInt16?
        var follows = false
        for block in blocks {
            switch block {
            case .preserved: continue
            case .table(let table) where body.tables[table.id] == nil: continue
            case .paragraph(let paragraph) where body.additions.contains(paragraph.id) && paragraph.inlines.isEmpty: continue
            default: break
            }
            let paragraph: Paragraph? = if case .paragraph(let paragraph) = block { paragraph } else { nil }
            // Without the table that was between them, two halves of a paragraph are paragraphs of their own.
            let isSplit = follows && paragraph != nil
            follows = paragraph != nil
            if body.continuations.contains(block.id), !text.paragraphs.isEmpty, !isSplit {
                // The text after a table set in a paragraph is that paragraph's.
                if text.paragraphs[text.paragraphs.count - 1] == nil { text.paragraphs[text.paragraphs.count - 1] = paragraph }
            } else {
                if let owed {
                    text.units.append(Unit(code: owed, key: Int(owed), paragraph: text.paragraphs.count - 1))
                }
                text.paragraphs.append(paragraph)
            }
            owed = 0x0A
            switch block {
            case .table(let table):
                let object = body.tables[table.id]!
                text.units.append(Unit(
                    code: 0xFFFC, key: Self.attachmentKey(object), paragraph: text.paragraphs.count - 1, object: object
                ))
            case .paragraph(let paragraph):
                owed = append(paragraph, to: &text)
            case .preserved:
                break
            }
        }
        return text
    }

    /// Adds a paragraph's content to the text, and gives the break that ends it.
    private func append(_ paragraph: Paragraph, to text: inout NewText) -> UInt16 {
        let lastContent = paragraph.inlines.lastIndex { !$0.content.isMarker }
        var endsWithPageBreak = false
        var fieldDepth = 0
        var fieldCode = ""
        for (position, inline) in paragraph.inlines.enumerated() {
            if let marker = CommentAnchors.marker(inline) {
                if marker.kind == "commentRangeStart" { text.commentStarts[marker.id] = text.units.count }
                if marker.kind == "commentRangeEnd" { text.commentEnds[marker.id] = text.units.count }
                continue
            }
            if let marker = BookmarkAnchors.marker(inline) {
                text.bookmarks.append((text.units.count, marker.id, marker.name))
                continue
            }
            let index = text.inlines.count
            text.inlines.append(inline)
            func emit(_ code: UInt16, key: Int? = nil, object: UInt64? = nil) {
                text.units.append(Unit(
                    code: code, key: key ?? Int(code), paragraph: text.paragraphs.count - 1, inline: index, object: object
                ))
            }
            if case .runChild(let xml, _) = inline.content, xml.contains("fldChar") {
                if xml.contains("\"begin\"") {
                    if fieldDepth == 0 { fieldCode = "" }
                    fieldDepth += 1
                } else if xml.contains("\"end\""), fieldDepth > 0 {
                    fieldDepth -= 1
                    // A page number or count is one attachment; other fields have no place in Pages.
                    let code = fieldCode.trimmingCharacters(in: .whitespaces).uppercased()
                    if fieldDepth == 0, code.hasPrefix("PAGE") || code.hasPrefix("NUMPAGES") {
                        emit(0xFFFC, key: Self.fieldKey(countsPages: code.hasPrefix("NUMPAGES")))
                    }
                }
                continue
            }
            if fieldDepth > 0 {
                if case .runChild(let xml, _) = inline.content, xml.contains("instrText") {
                    fieldCode += XMLLite.unescape(xml.replacing(#/<[^>]*>/#, with: ""))
                }
                continue
            }
            switch inline.content {
            case .text(let string):
                for unit in string.utf16 { emit(unit) }
            case .tab:
                emit(0x09)
            case .lineBreak:
                emit(0x2028)
            case .pageBreak, .columnBreak:
                if position == lastContent {
                    endsWithPageBreak = true
                } else {
                    // A break within the paragraph ends it there, and the rest is a paragraph like it.
                    text.units.append(Unit(code: 0x05, key: 0x05, paragraph: text.paragraphs.count - 1))
                    text.paragraphs.append(paragraph)
                }
            case .image(let image):
                if let object = body.images[image.pagesPictureKey] {
                    emit(0xFFFC, key: Self.attachmentKey(object), object: object)
                }
            case .note(let reference):
                if let object = body.notes[reference.id] {
                    emit(0x0E, key: Self.noteKey(object), object: object)
                }
            case .runChild, .paragraphChild:
                break
            }
        }
        if paragraph.section != nil { return 0x04 }
        return endsWithPageBreak ? 0x05 : 0x0A
    }

    /// The text as read: each unit, and the key of each the reader turned into the document's content.
    private struct OldText {
        var codes: [UInt16]
        /// The index of each unit the document has, in order, and its key.
        var visible: [Int] = []
        var keys: [Int] = []
        /// The paragraph each unit is in, and where each paragraph starts.
        var paragraphs: [Int] = []
        var starts: [Int] = [0]
    }

    private func oldText(_ storage: ProtoMessage) -> OldText {
        var text = OldText(codes: Array(storage.strings(3).joined().utf16))
        let attachments = ObjectEntries(storage.message(9))
        let footnotes = ObjectEntries(storage.message(16))
        let shown = Set(body.images.values).union(body.tables.values)
        let notes = Set(body.notes.values)
        text.paragraphs.reserveCapacity(text.codes.count)
        for (index, code) in text.codes.enumerated() {
            text.paragraphs.append(text.starts.count - 1)
            var key: Int?
            switch code {
            case 0x0A, 0x2029:
                key = 0x0A
            case 0x04, 0x05, 0x09, 0x2028:
                key = Int(code)
            case 0xFFFC:
                if let object = attachments.object(at: index) {
                    if shown.contains(object) {
                        key = Self.attachmentKey(object)
                    } else if let field = archive[object], field.type == PagesReader.Types.pageNumber {
                        key = Self.fieldKey(countsPages: field.message.message(1)?.uint(2) == 1)
                    }
                }
            case 0x0E:
                if let object = footnotes.object(at: index), notes.contains(object) { key = Self.noteKey(object) }
            case 0x00..<0x20:
                key = nil
            default:
                key = Int(code)
            }
            if let key {
                text.visible.append(index)
                text.keys.append(key)
            }
            if [0x0A, 0x2029, 0x04, 0x05].contains(code) { text.starts.append(index + 1) }
        }
        return text
    }

    /// One unit of the text as written: kept from the text as read, or new.
    private struct Final {
        var code: UInt16
        var old: Int?
        var new: Int?
    }

    /// The text to write: the new text, with the old's units kept where
    /// they were, and those the document does not show, such as markers
    /// for objects Libretto leaves out, put back beside what they were by.
    private func merged(old: OldText, new: NewText) -> [Final] {
        let newKeys = new.units.map(\.key)
        var matches = PagesTextAlignment.matches(old: old.keys, new: newKeys, isBreak: Self.isBreak)
            .map { $0.map { old.visible[$0] } }
        // A character is kept whole, or not at all.
        for index in matches.indices {
            guard let match = matches[index] else { continue }
            let code = new.units[index].code
            if UTF16.isLeadSurrogate(code), index + 1 >= matches.count || matches[index + 1] != match + 1 {
                matches[index] = nil
            } else if UTF16.isTrailSurrogate(code), index == 0 || matches[index - 1] != match - 1 {
                matches[index] = nil
            }
        }
        var newIndexOfOld: [Int: Int] = [:]
        for (index, match) in matches.enumerated() {
            if let match { newIndexOfOld[match] = index }
        }
        // Each hidden unit goes before the next kept unit, or else after the last.
        var before: [Int: [Int]] = [:]
        var after: [Int] = []
        var pending: [Int] = []
        let shown = Set(old.visible)
        var lastKept: Int?
        for index in old.codes.indices {
            if let newIndex = newIndexOfOld[index] {
                before[newIndex, default: []] += pending
                pending = []
                lastKept = newIndex
            } else if !shown.contains(index) {
                pending.append(index)
            }
        }
        if lastKept != nil { after = pending }
        var result: [Final] = []
        result.reserveCapacity(new.units.count + old.codes.count - old.visible.count)
        for (index, unit) in new.units.enumerated() {
            for hidden in before[index] ?? [] { result.append(Final(code: old.codes[hidden], old: hidden)) }
            if let match = matches[index] {
                result.append(Final(code: old.codes[match], old: match, new: index))
            } else {
                result.append(Final(code: unit.code, new: index))
            }
            if index == lastKept { for hidden in after { result.append(Final(code: old.codes[hidden], old: hidden)) } }
        }
        return result
    }

    // MARK: The storage

    private mutating func writeComments(_ new: NewText, text: [Final], storageID: UInt64, into written: inout ProtoMessage) throws {
        guard PagesWriter.canWriteComments(document, body: body),
              let path = archive.locations[storageID], let registry = body.authorStorage,
              let authorPath = archive.locations[registry], var authors = archive[registry]?.message,
              UInt64(document.comments.count) <= (UInt64.max - lastIdentifier) / 3 else {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }
        guard !document.comments.isEmpty else {
            written.remove(23)
            return
        }
        var authorIDs: [String: UInt64] = [:]
        for ref in authors.messages(1) {
            if let id = ref.optionalUInt(1), let name = archive[id]?.message.string(1) { authorIDs[name] = id }
        }
        var added: [UInt64] = []
        for comment in document.comments where authorIDs[comment.author] == nil {
            let id = nextIdentifier()
            var author = ProtoMessage()
            author.set(1, .bytes(Array(comment.author.utf8)[...]))
            try saveAnnotation(id, type: 212, in: authorPath, message: author, references: [])
            authors.append(1, message: .reference(id))
            added.append(id)
            authorIDs[comment.author] = id
        }
        if !added.isEmpty {
            let refs = try file(at: authorPath).references(registry)
            try replace(registry, with: authors, references: refs + added)
        }
        var records: [String: UInt64] = [:]
        for comment in document.comments {
            records[comment.id] = body.commentRecords[comment.id] ?? nextIdentifier()
        }
        let replies = Dictionary(grouping: document.comments.filter { $0.parentParaID != nil }, by: \.parentParaID)
        var offsets = Array(repeating: text.count, count: new.units.count + 1)
        for (index, unit) in text.enumerated() {
            if let source = unit.new { offsets[source] = index }
        }
        var highlights = Array<UInt64?>(repeating: nil, count: text.count)
        let existing = Dictionary(body.comments.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for comment in document.comments {
            guard let id = records[comment.id], let author = authorIDs[comment.author] else { throw IWorkError.corrupt("comment") }
            var record = archive[id]?.message ?? ProtoMessage()
            record.set(1, .bytes(Array(comment.text.utf8)[...]))
            if !record.has(2), let date = comment.dateValue {
                var created = ProtoMessage()
                created.set(1, .fixed64(date.timeIntervalSinceReferenceDate.bitPattern))
                record.set(2, message: created)
            }
            if !record.has(5) {
                var uuid = ProtoMessage()
                uuid.set(1, .varint(UInt64.random(in: 0...UInt64.max)))
                uuid.set(2, .varint(UInt64.random(in: 0...UInt64.max)))
                record.set(5, message: uuid)
            }
            record.set(3, message: .reference(author))
            let children = (replies[comment.paraID] ?? []).compactMap { records[$0.id] }
            record.replace(4, withMessages: children.map(ProtoMessage.reference))
            try saveAnnotation(id, type: 3056, in: path, message: record, references: [author] + children)
            guard comment.parentParaID == nil else { continue }
            guard let start = new.commentStarts[comment.id], let end = new.commentEnds[comment.id],
                  offsets[start] < offsets[end] else { throw CocoaError(.fileWriteUnsupportedScheme) }
            let highlight = existing[comment.id] ?? nextIdentifier()
            var marker = archive[highlight]?.message ?? ProtoMessage()
            marker.set(1, message: .reference(id))
            if !marker.has(2) { marker.set(2, .bytes(Array(UUID().uuidString.utf8)[...])) }
            try saveAnnotation(highlight, type: 2013, in: path, message: marker, references: [id])
            for i in offsets[start]..<offsets[end] { highlights[i] = highlight }
        }
        written.set(23, message: ObjectEntries(runs(highlights)).message)
        try updateMetadata(addedTo: authorPath, annotations: added)
    }

    private mutating func saveAnnotation(_ id: UInt64, type: UInt64, in path: String, message: ProtoMessage,
                                         references: [UInt64]) throws {
        if archive[id] != nil {
            try replace(id, with: message, references: references)
        } else {
            var file = try file(at: path)
            file.append(id, type: type, version: file.version(ofType: type) ?? [1, 0, 5], message: message, references: references)
            archives[path] = file
        }
    }

    private mutating func writeBookmarks(_ new: NewText, text: [Final], storageID: UInt64, into written: inout ProtoMessage) throws {
        guard !new.bookmarks.isEmpty else {
            written.remove(15)
            return
        }
        guard let path = archive.locations[storageID], new.bookmarks.count.isMultiple(of: 2) else {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }
        var offsets = Array(repeating: text.count, count: new.units.count + 1)
        for (index, unit) in text.enumerated() {
            if let source = unit.new { offsets[source] = index }
        }
        let type = UInt64(PagesReader.Types.bookmark)
        var file = try file(at: path)
        let version = file.version(ofType: type) ?? [1, 0, 5]
        let previousID = lastIdentifier
        var entries: [(index: Int, object: UInt64?)] = []
        var keys = Set<String>()
        for i in stride(from: 0, to: new.bookmarks.count, by: 2) {
            let start = new.bookmarks[i], end = new.bookmarks[i + 1]
            let lower = offsets[start.offset], upper = offsets[end.offset]
            guard let name = start.name, !name.isEmpty, start.id == end.id, end.name == nil,
                  keys.insert(start.id).inserted, lower <= upper else { throw CocoaError(.fileWriteUnsupportedScheme) }
            let id: UInt64
            var field: ProtoMessage
            if let existing = UInt64(start.id), body.bookmarks.contains(existing), let original = file.message(existing) {
                id = existing
                field = original
            } else {
                guard lastIdentifier < UInt64.max else { throw IWorkError.notAnIWorkDocument }
                id = nextIdentifier()
                field = Self.smartField()
            }
            field.set(2, .bytes(Array(name.utf8)[...]))
            field.set(3, .varint(upper > lower ? 1 : 0))
            if body.bookmarks.contains(id) {
                if let original = archive[id]?.message, original.string(2) != name || (original.uint(3) != 0) != (upper > lower) {
                    bookmarkChanged = true
                    file.replace(id, with: field, references: file.references(id))
                }
            } else {
                field.set(4, .varint(0))
                file.append(id, type: type, version: version, message: field, references: [])
            }
            if entries.last?.index == lower, entries.last?.object == nil { entries.removeLast() }
            guard entries.last.map({ $0.index < lower }) ?? true else { throw CocoaError(.fileWriteUnsupportedScheme) }
            if entries.isEmpty && lower > 0 { entries.append((0, nil)) }
            entries.append((lower, id))
            if upper > lower { entries.append((upper, nil)) }
        }
        written.set(15, message: ObjectEntries(entries).message)
        archives[path] = file
        if lastIdentifier != previousID { try updateMetadata(addedTo: path) }
    }

    private static func smartField() -> ProtoMessage {
        var identity = ProtoMessage()
        identity.set(1, .bytes(Array(UUID().uuidString.utf8)[...]))
        var field = ProtoMessage()
        field.set(1, message: identity)
        return field
    }

    private mutating func linkFields(_ inlines: [Inline], storageID: UInt64) throws -> [String: UInt64] {
        var fields: [String: UInt64] = [:]
        var pending: [String: String] = [:]
        for inline in inlines {
            guard let link = inline.hyperlink, let key = link.relationshipID, fields[key] == nil else { continue }
            let address = document.package.addedLinks[key] ?? link.url?.absoluteString
            if let original = body.links[key], let target = archive[original]?.message.string(2), address == nil || address == target {
                fields[key] = original
                continue
            }
            guard let address, !address.isEmpty else { throw CocoaError(.fileWriteUnsupportedScheme) }
            pending[key] = address
        }
        guard !pending.isEmpty else { return fields }
        guard let path = archive.locations[storageID], UInt64(pending.count) <= UInt64.max - lastIdentifier,
              let metadata = archive.objects(ofType: Self.packageMetadataType).first?.identifier,
              let metadataPath = archive.locations[metadata], var message = try file(at: metadataPath).message(metadata) else {
            throw IWorkError.notAnIWorkDocument
        }
        let type = UInt64(PagesReader.Types.hyperlink)
        var file = try file(at: path)
        let version = file.version(ofType: type) ?? [1, 0, 5]
        for (key, address) in pending.sorted(by: { $0.key < $1.key }) {
            var field = Self.smartField()
            field.set(2, .bytes(Array(address.utf8)[...]))
            let id = nextIdentifier()
            file.append(id, type: type, version: version, message: field, references: [])
            fields[key] = id
        }
        archives[path] = file
        message.set(1, .varint(lastIdentifier))
        try replacePreservingReferences(metadata, message)
        return fields
    }

    private mutating func writeStorage(_ storage: ProtoMessage, id: UInt64, replacement: NewText? = nil, blocks: [Block]? = nil) throws -> ProtoMessage {
        let old = oldText(storage)
        let new = replacement ?? newText(blocks ?? document.body)
        let text: [Final]
        if replacement != nil {
            let matches = PagesTextAlignment.matches(old: old.codes.map(Int.init), new: new.units.map { Int($0.code) }, isBreak: Self.isBreak)
            text = new.units.enumerated().map { Final(code: $0.element.code, old: matches[$0.offset], new: $0.offset) }
        } else {
            text = merged(old: old, new: new)
        }
        var written = storage

        // Paragraphs: where each starts in the text written, and the one as read it most is.
        var starts = [0]
        for (index, unit) in text.enumerated() where [0x0A, 0x2029, 0x04, 0x05].contains(unit.code) {
            starts.append(index + 1)
        }
        let paragraphCount = starts.count
        var candidates: [Int?] = []
        for paragraph in 0..<paragraphCount {
            let end = paragraph + 1 < paragraphCount ? starts[paragraph + 1] : text.count
            let kept = text[starts[paragraph]..<end].first { $0.old != nil }?.old
            candidates.append(kept.map { old.paragraphs[$0] })
        }
        // A paragraph as read is carried on by the first written from it; any others are new.
        var claimed = Set<Int>()
        let firstUses = candidates.map { candidate in candidate.map { claimed.insert($0).inserted } ?? false }

        let oldStyles = ObjectEntries(storage.message(5))
        let oldLists = ObjectEntries(storage.message(7))
        let oldData = ValueEntries(entries: Self.paragraphData(storage.message(6)))
        let oldStarts = ValueEntries(entries: Self.paragraphData(storage.message(14)))
        var styles: [UInt64?] = []
        var lists: [UInt64?] = []
        var data: [[UInt64]] = []
        var listStarts: [[UInt64]] = []
        for paragraph in 0..<paragraphCount {
            let model = paragraph < new.paragraphs.count ? new.paragraphs[paragraph] : nil
            let oldStart = candidates[paragraph].map { old.starts[$0] }
            let candidateStyle: UInt64? = oldStart.map { oldStyles.inheritedObject(at: $0) }
                ?? (styles.last ?? oldStyles.inheritedObject(at: 0))
            let candidateList: UInt64? = oldStart.map { oldLists.inheritedObject(at: $0) }
                ?? (lists.last ?? oldLists.inheritedObject(at: 0))
            let list = model?.properties.list.flatMap { $0.numberingID == 0 ? nil : $0 }
            let style = paragraphStyle(for: model, candidate: candidateStyle, isListed: list != nil)
            styles.append(style)
            let listStyle = self.listStyle(for: list, model: model, candidate: candidateList, paragraphStyle: style)
            lists.append(listStyle)
            let firstUse = firstUses[paragraph] && listStyle == candidateList
            let oldValue = oldStart.flatMap { oldData.value(at: $0) } ?? [0, 0]
            let exact = oldStart.map { start in oldData.entries.contains { $0.index == start } } ?? false
            if let list {
                data.append([UInt64(list.level), firstUse && exact ? oldValue[1] : 0])
            } else {
                data.append([0, 0])
            }
            listStarts.append(firstUse ? (oldStart.flatMap { oldStarts.value(at: $0) } ?? [0, 0]) : [0, 0])
        }

        // Paragraph styles: an entry at every paragraph, naming its style where it changes.
        var styleEntries: [(index: Int, object: UInt64?)] = []
        for (paragraph, style) in styles.enumerated() {
            styleEntries.append((starts[paragraph], paragraph > 0 && styles[paragraph - 1] == style ? nil : style))
        }
        written.set(5, message: ObjectEntries(styleEntries).message)
        written.set(7, message: ObjectEntries(Self.paragraphRuns(lists, starts: starts)).message)
        written.set(6, message: Self.paragraphDataMessage(Self.paragraphRuns(data, starts: starts)))
        if storage.has(14) || listStarts.contains(where: { $0 != [0, 0] }) {
            written.set(14, message: Self.paragraphDataMessage(Self.paragraphRuns(listStarts, starts: starts)))
        }

        // Each unit's paragraph, and the inline it was written from.
        var paragraphOfUnit: [Int] = []
        paragraphOfUnit.reserveCapacity(text.count)
        var paragraph = 0
        for unit in text {
            paragraphOfUnit.append(paragraph)
            if [0x0A, 0x2029, 0x04, 0x05].contains(unit.code) { paragraph += 1 }
        }
        func inline(_ unit: Final) -> Inline? {
            unit.new.flatMap { new.units[$0].inline }.map { new.inlines[$0] }
        }
        func isBreak(_ unit: Final) -> Bool { [0x0A, 0x2029, 0x04, 0x05].contains(unit.code) }

        // Character styles.
        let oldCharacters = ObjectEntries(storage.message(8))
        var characters: [UInt64?] = []
        characters.reserveCapacity(text.count)
        for (index, unit) in text.enumerated() {
            let candidate = unit.old.map { oldCharacters.object(at: $0) }
            if isBreak(unit) {
                // Paragraph breaks have no style; Pages gives page breaks the text's.
                characters.append(candidate ?? nil)
            } else if let inline = inline(unit) {
                characters.append(characterStyle(
                    for: inline, paragraphStyle: styles[paragraphOfUnit[index]], candidate: candidate,
                    known: oldCharacters.objects
                ))
            } else {
                characters.append(candidate ?? nil)
            }
        }
        written.set(8, message: ObjectEntries(runs(characters)).message)

        // Attachments and footnotes, at their own units only.
        let oldAttachments = ObjectEntries(storage.message(9))
        let oldFootnotes = ObjectEntries(storage.message(16))
        var attachments: [(index: Int, object: UInt64?)] = []
        var footnotes: [(index: Int, object: UInt64?)] = []
        var dropped = Set<Int>()
        for (index, unit) in text.enumerated() where unit.code == 0xFFFC || unit.code == 0x0E {
            let entries = unit.code == 0xFFFC ? oldAttachments : oldFootnotes
            let object = unit.old.map { entries.object(at: $0) } ?? unit.new.flatMap { new.units[$0].object }
            guard let object else {
                dropped.insert(index)
                continue
            }
            if unit.code == 0xFFFC { attachments.append((index, object)) } else { footnotes.append((index, object)) }
        }

        // Tables Libretto does not model follow the text they were on.
        func remapped<Value: Equatable>(_ value: (Int) -> Value, empty: Value) -> [Value] {
            var values: [Value] = []
            values.reserveCapacity(text.count)
            for unit in text {
                if let old = unit.old {
                    values.append(value(old))
                } else {
                    values.append(values.last ?? (old.codes.isEmpty ? empty : value(0)))
                }
            }
            return values
        }
        let links = try linkFields(new.inlines, storageID: id)
        func objectTable(_ number: Int, adjust: (Int, Final, UInt64?) -> UInt64? = { $2 }) {
            guard storage.has(number) || (number == 11 && !links.isEmpty) else { return }
            let entries = ObjectEntries(storage.message(number))
            var values = remapped({ entries.object(at: $0) }, empty: nil)
            for index in values.indices { values[index] = adjust(index, text[index], values[index]) }
            written.set(number, message: ObjectEntries(runs(values)).message)
        }
        for number in [12, 17, 18, 27, 28] { objectTable(number) }
        if id == body.storage, !body.hasOpaqueBookmarks, !new.bookmarks.isEmpty || !body.bookmarks.isEmpty {
            try writeBookmarks(new, text: text, storageID: id, into: &written)
        } else {
            objectTable(15)
        }

        // Links follow the document: a link it has is set, and one it took away is cleared.
        let linkObjects = Set(body.links.values)
        var overlapsField = false
        objectTable(11) { _, unit, value in
            if isBreak(unit) { return value.flatMap { linkObjects.contains($0) ? nil : $0 } }
            guard let inline = inline(unit) else { return value }
            if let id = inline.hyperlink?.relationshipID, let link = links[id] {
                if unit.old != nil, let value, !linkObjects.contains(value) { overlapsField = true }
                return link
            }
            return value.flatMap { linkObjects.contains($0) ? nil : $0 }
        }
        if overlapsField { throw CocoaError(.fileWriteUnsupportedScheme) }
        // Tracked changes stay where the document still tracks them; new text is not tracked.
        for (number, kind) in [(21, Revision.Kind.insertion), (22, .deletion)] where storage.has(number) {
            let entries = ObjectEntries(storage.message(number))
            let values = text.enumerated().map { index, unit -> UInt64? in
                guard let old = unit.old, let object = entries.object(at: old) else { return nil }
                if isBreak(unit) {
                    let model = paragraphOfUnit[index] < new.paragraphs.count ? new.paragraphs[paragraphOfUnit[index]] : nil
                    return model?.markRevision?.kind == kind ? object : nil
                }
                guard let inline = inline(unit) else { return object }
                return inline.revision?.kind == kind ? object : nil
            }
            written.set(number, message: ObjectEntries(runs(values)).message)
        }
        if id == body.storage, commentsChanged {
            try writeComments(new, text: text, storageID: id, into: &written)
        } else {
            objectTable(23)
        }
        for number in [19, 20] where storage.has(number) {
            let entries = ValueEntries(entries: (storage.message(number)?.messages(1) ?? []).map {
                (Int(clamping: $0.uint(1)), $0.string(2))
            })
            let values = remapped({ entries.value(at: $0) ?? nil }, empty: nil)
            var table = ProtoMessage()
            for run in runs(values) {
                var entry = ProtoMessage()
                entry.append(1, .varint(UInt64(run.index)))
                if let string = run.object { entry.append(2, .bytes(Array(string.utf8)[...])) }
                table.append(1, message: entry)
            }
            written.set(number, message: table)
        }
        if storage.has(24) {
            let entries = ValueEntries(entries: Self.paragraphData(storage.message(24)))
            let values = remapped({ entries.value(at: $0) ?? [0, 0] }, empty: [0, 0])
            written.set(24, message: Self.paragraphDataMessage(runs(values)))
        }
        var finalIndex: [Int: Int] = [:]
        for (index, unit) in text.enumerated() {
            if let old = unit.old { finalIndex[old] = index }
        }
        for number in [25, 26] where storage.has(number) {
            var table = ProtoMessage()
            for entry in storage.message(number)?.messages(1) ?? [] {
                guard let range = entry.message(1) else { continue }
                let location = Int(clamping: range.uint(1))
                let kept = (location..<(location + Int(clamping: range.uint(2)))).compactMap { finalIndex[$0] }
                guard let first = kept.min(), let last = kept.max() else { continue }
                var moved = entry
                var newRange = ProtoMessage()
                newRange.append(1, .varint(UInt64(first)))
                newRange.append(2, .varint(UInt64(last - first + 1)))
                moved.set(1, message: newRange)
                table.append(1, message: moved)
            }
            written.set(number, message: table)
        }

        // Attachments with nothing to stand for are left out, and everything after them moves back.
        if !dropped.isEmpty {
            written = Self.removing(dropped, from: written, count: text.count)
            attachments = attachments.map { (Self.shifted($0.index, past: dropped), $0.object) }
            footnotes = footnotes.map { (Self.shifted($0.index, past: dropped), $0.object) }
        }
        if storage.has(9) || !attachments.isEmpty { written.set(9, message: ObjectEntries(attachments).message) }
        if storage.has(16) || !footnotes.isEmpty { written.set(16, message: ObjectEntries(footnotes).message) }
        let codes = text.enumerated().compactMap { dropped.contains($0.offset) ? nil : $0.element.code }
        written.replace(3, with: [.bytes(Array(String(decoding: codes, as: UTF16.self).utf8)[...])])
        return written
    }

    /// The values for each paragraph, as entries at the paragraphs where they change.
    private static func paragraphRuns<Value: Equatable>(_ values: [Value], starts: [Int]) -> [(index: Int, object: Value)] {
        var result: [(index: Int, object: Value)] = []
        for (paragraph, value) in values.enumerated() where paragraph == 0 || result.last?.object != value {
            result.append((starts[paragraph], value))
        }
        return result
    }

    private static func paragraphData(_ message: ProtoMessage?) -> [(index: Int, value: [UInt64])] {
        (message?.messages(1) ?? []).map { (Int(clamping: $0.uint(1)), [$0.uint(2), $0.uint(3)]) }
    }

    private static func paragraphDataMessage(_ entries: [(index: Int, object: [UInt64])]) -> ProtoMessage {
        var table = ProtoMessage()
        for entry in entries {
            var attribute = ProtoMessage()
            attribute.append(1, .varint(UInt64(entry.index)))
            attribute.append(2, .varint(entry.object.first ?? 0))
            attribute.append(3, .varint(entry.object.last ?? 0))
            table.append(1, message: attribute)
        }
        return table
    }

    private static func shifted(_ index: Int, past dropped: Set<Int>) -> Int {
        index - dropped.count { $0 < index }
    }

    /// A storage's tables with units taken out of the text they index.
    private static func removing(_ dropped: Set<Int>, from storage: ProtoMessage, count: Int) -> ProtoMessage {
        var storage = storage
        for number in 5...28 where ![9, 16, 25, 26].contains(number) {
            guard var table = storage.message(number) else { continue }
            var entries: [ProtoMessage] = []
            for var entry in table.messages(1) {
                // An entry at a unit taken out applies from the unit after it, unless another does.
                entry.set(1, .varint(UInt64(shifted(Int(clamping: entry.uint(1)), past: dropped))))
                if let last = entries.last, last.uint(1) == entry.uint(1) { entries.removeLast() }
                entries.append(entry)
            }
            table.replace(1, withMessages: entries)
            storage.set(number, message: table)
        }
        return storage
    }

    // MARK: Paragraph styles

    /// What a paragraph in a style looks like, made or not.
    private mutating func paragraphLook(_ style: UInt64?) -> ParagraphProperties {
        if let style, let made = madeParagraphLooks[style] { return made.properties }
        return converter.paragraphProperties(of: style)
    }

    /// What a paragraph looks like, in the terms both Pages and the document have.
    private static func comparable(_ properties: ParagraphProperties, isListed: Bool) -> ParagraphProperties {
        func nonzero(_ value: Int?) -> Int? { value == 0 ? nil : value }
        var result = ParagraphProperties()
        let headings: [ParagraphStyleChoice] = [.heading1, .heading2, .heading3]
        if let level = headings.firstIndex(where: { $0.defaultID == properties.styleID }) {
            result.outlineLevel = level
        } else if properties.styleID == nil {
            result.outlineLevel = properties.outlineLevel
        }
        result.alignment = properties.alignment == .leading ? nil : properties.alignment
        result.spacingBefore = nonzero(properties.spacingBefore)
        result.spacingAfter = nonzero(properties.spacingAfter)
        result.lineSpacing = properties.lineSpacing == LineSpacing(line: 240, rule: .auto) ? nil : properties.lineSpacing
        if !isListed {
            result.indentLeft = nonzero(properties.indentLeft)
            result.indentFirstLine = nonzero(properties.indentFirstLine)
        }
        result.indentRight = nonzero(properties.indentRight)
        result.keepNext = properties.keepNext == true ? true : nil
        result.keepLines = properties.keepLines == true ? true : nil
        result.pageBreakBefore = properties.pageBreakBefore == true ? true : nil
        result.widowControl = properties.widowControl == false ? false : nil
        result.shadingHex = properties.shadingHex?.uppercased()
        result.tabStops = properties.tabStops?.isEmpty == false ? properties.tabStops : nil
        return result
    }

    /// The paragraph style for a paragraph: the one it had, if it still
    /// looks as that does, or one that does, made if Pages has none.
    private mutating func paragraphStyle(for paragraph: Paragraph?, candidate: UInt64?, isListed: Bool) -> UInt64? {
        guard let paragraph else { return candidate }
        let wanted = Self.comparable(paragraph.properties, isListed: isListed)
        if Self.comparable(paragraphLook(candidate), isListed: isListed) == wanted { return candidate }
        let key = ParagraphKey(properties: wanted, isListed: isListed)
        if let found = foundParagraphStyles[key] { return found }
        let known = knownParagraphStyles
        var found = known.first { Self.comparable(paragraphLook($0), isListed: isListed) == wanted }
        if found == nil { found = makeParagraphStyle(wanted, isListed: isListed, candidate: candidate) ?? candidate }
        foundParagraphStyles[key] = .some(found)
        return found
    }

    /// The paragraph styles the body uses, and those made for it.
    private var knownParagraphStyles: [UInt64] {
        var seen = Set<UInt64>()
        let used = ObjectEntries(archive[body.storage]?.message.message(5)).objects.filter { seen.insert($0).inserted }
        return used + madeStyles.filter { $0.type == PagesReader.Types.paragraphStyle }.map(\.identifier)
    }

    /// The style a style is a variation of, or the style itself.
    private func namedStyle(_ style: UInt64) -> UInt64 {
        var current = style
        for _ in 0..<32 {
            guard let message = archive[current]?.message, let base = message.message(1), base.bool(4) == true,
                  let parent = base.reference(3) else { return current }
            current = parent
        }
        return current
    }

    /// A variation of a named style that looks as wanted: of the
    /// candidate's, if it is the right kind of paragraph, or of one that is.
    private mutating func makeParagraphStyle(_ wanted: ParagraphProperties, isListed: Bool, candidate: UInt64?) -> UInt64? {
        guard let stylesheet else { return nil }
        let level = wanted.outlineLevel
        var parent = candidate.map(namedStyle)
        if parent == nil || Self.comparable(paragraphLook(parent), isListed: isListed).outlineLevel != level {
            var seen = Set<UInt64>()
            let named = knownParagraphStyles.filter { madeParagraphLooks[$0] == nil }.map(namedStyle)
                + archive.objects(ofType: PagesReader.Types.paragraphStyle).map(\.identifier).filter {
                    archive[$0]?.message.message(1)?.bool(4) != true && archive.locations[$0] == archive.locations[stylesheet]
                }
            parent = named.filter { seen.insert($0).inserted }.first {
                Self.comparable(paragraphLook($0), isListed: isListed).outlineLevel == level
            } ?? parent
        }
        guard let parent else { return nil }
        let base = Self.comparable(paragraphLook(parent), isListed: isListed)
        var properties = ProtoMessage()
        func points(_ twips: Int?) -> ProtoMessage.Value { .fixed32(Float(Double(twips ?? 0) / 20).bitPattern) }
        func flag(_ value: Bool) -> ProtoMessage.Value { .varint(value ? 1 : 0) }
        if wanted.alignment != base.alignment {
            let codes: [ParagraphAlignment: UInt64] = [.leading: 0, .trailing: 1, .center: 2, .justified: 3]
            properties.append(1, .varint(codes[wanted.alignment ?? .leading] ?? 0))
        }
        if wanted.shadingHex != base.shadingHex {
            if let hex = wanted.shadingHex {
                properties.append(6, message: Self.color(hex))
            } else {
                properties.append(5, flag(true))
            }
        }
        if !isListed, wanted.indentLeft != base.indentLeft || wanted.indentFirstLine != base.indentFirstLine {
            // Pages measures the first line from the margin; Word, from the other lines.
            properties.append(7, points((wanted.indentLeft ?? 0) + (wanted.indentFirstLine ?? 0)))
            properties.append(11, points(wanted.indentLeft))
        }
        if wanted.keepLines != base.keepLines { properties.append(9, flag(wanted.keepLines == true)) }
        if wanted.keepNext != base.keepNext { properties.append(10, flag(wanted.keepNext == true)) }
        if wanted.lineSpacing != base.lineSpacing {
            var spacing = ProtoMessage()
            let line = wanted.lineSpacing ?? LineSpacing(line: 240, rule: .auto)
            switch line.rule {
            case .auto:
                spacing.append(1, .varint(0))
                spacing.append(2, .fixed32(Float(Double(line.line) / 240).bitPattern))
            case .atLeast:
                spacing.append(1, .varint(1))
                spacing.append(2, points(line.line))
            case .exact:
                spacing.append(1, .varint(2))
                spacing.append(2, points(line.line))
            }
            properties.append(13, message: spacing)
        }
        if wanted.pageBreakBefore != base.pageBreakBefore { properties.append(14, flag(wanted.pageBreakBefore == true)) }
        if wanted.indentRight != base.indentRight { properties.append(19, points(wanted.indentRight)) }
        if wanted.spacingAfter != base.spacingAfter { properties.append(20, points(wanted.spacingAfter)) }
        if wanted.spacingBefore != base.spacingBefore { properties.append(21, points(wanted.spacingBefore)) }
        if wanted.tabStops != base.tabStops {
            var tabs = ProtoMessage()
            let alignments: [TabStop.Alignment: UInt64] = [.left: 0, .center: 1, .right: 2, .decimal: 3]
            let leaders = ["dot": ".", "hyphen": "-", "underscore": "_", "middleDot": "\u{00B7}"]
            for stop in wanted.tabStops ?? [] where stop.alignment != .clear && stop.alignment != .bar {
                var tab = ProtoMessage()
                tab.append(1, points(stop.position))
                tab.append(2, .varint(alignments[stop.alignment] ?? 0))
                if let leader = stop.leader.flatMap({ leaders[$0] }) { tab.append(3, .bytes(Array(leader.utf8)[...])) }
                tabs.append(1, message: tab)
            }
            properties.append(25, message: tabs)
        }
        if wanted.widowControl != base.widowControl { properties.append(26, flag(wanted.widowControl != false)) }
        if wanted.outlineLevel != base.outlineLevel, let level = wanted.outlineLevel {
            properties.append(27, .varint(UInt64(level)))
        }
        guard !properties.fields.isEmpty else { return parent }

        let key = ProtoMessage.reference(parent).encoded + properties.encoded
        if let made = madeParagraphStyles[key] { return made }
        var style = ProtoMessage()
        style.append(1, message: Self.variation(of: parent, in: stylesheet))
        style.append(10, .varint(UInt64(properties.fields.count)))
        style.append(11, message: ProtoMessage())
        style.append(12, message: properties)
        let identifier = nextIdentifier()
        madeStyles.append((identifier, PagesReader.Types.paragraphStyle, style, parent))
        madeParagraphStyles[key] = identifier
        let (format, characters) = converter.paragraphStyle(parent)
        let overlaid = format.overlaid(with: PagesParagraphProperties(properties))
        var look = overlaid.paragraphProperties
        look.lineSpacing = overlaid.lineSpacing(fontSize: characters.fontSize)
        madeParagraphLooks[identifier] = (parent, look)
        return identifier
    }

    /// A `TSS.StyleArchive` for a variation of a style.
    private static func variation(of parent: UInt64, in stylesheet: UInt64) -> ProtoMessage {
        var base = ProtoMessage()
        base.append(3, message: .reference(parent))
        base.append(4, .varint(1))
        base.append(5, message: .reference(stylesheet))
        return base
    }

    /// A `TSP.Color` in sRGB.
    private static func color(_ hex: String) -> ProtoMessage {
        let value = UInt32(hex.prefix(6), radix: 16) ?? 0
        var color = ProtoMessage()
        color.append(1, .varint(1))
        for (field, shift) in [(3, 16), (4, 8), (5, 0)] {
            color.append(field, .fixed32(Float(Double(value >> UInt32(shift) & 0xFF) / 255).bitPattern))
        }
        color.append(6, .fixed32(Float(1).bitPattern))
        color.append(12, .varint(1))
        color.append(13, .fixed32(Float(1).bitPattern))
        return color
    }

    // MARK: Lists

    /// The list style for a paragraph: none, the one its list came from, or
    /// for a list made in Libretto, one of Pages' of the same kind.
    private mutating func listStyle(
        for list: ListReference?, model: Paragraph?, candidate: UInt64?, paragraphStyle: UInt64?
    ) -> UInt64? {
        guard model != nil else { return candidate }
        guard let list else {
            if let candidate, isUnlabelled(candidate) { return candidate }
            let known = ObjectEntries(archive[body.storage]?.message.message(7)).objects
            return known.first(where: isUnlabelled) ?? paragraphStyle.flatMap(listStyle(of:)).flatMap { isUnlabelled($0) ? $0 : nil }
                ?? candidate
        }
        if let style = body.lists[list.numberingID] { return style }
        let numbered = document.numbering.kind(of: list.numberingID) == .numbered
        let match = body.lists.sorted { $0.key < $1.key }.first { _, style in
            (archive[style]?.message.uints(11).first == 3) == numbered
        }
        return match?.value ?? candidate
    }

    /// Whether a list style labels nothing, as a paragraph in no list is in.
    private func isUnlabelled(_ style: UInt64) -> Bool {
        guard let object = archive[style], object.type == PagesReader.Types.listStyle else { return false }
        return (object.message.uints(11).first ?? 0) == 0
    }

    /// The list style a paragraph style puts its paragraphs in.
    private func listStyle(of paragraphStyle: UInt64) -> UInt64? {
        var current: UInt64? = madeParagraphLooks[paragraphStyle]?.parent ?? paragraphStyle
        for _ in 0..<32 {
            guard let style = current, let message = archive[style]?.message else { return nil }
            if let list = message.message(12)?.reference(40) { return list }
            current = message.message(1)?.reference(3)
        }
        return nil
    }

    // MARK: Character styles

    /// What text looks like, in the terms both Pages and the document have.
    private static func comparable(_ style: RunStyle) -> RunStyle {
        var result = RunStyle()
        result.fontName = style.fontName
        result.fontSize = style.fontSize
        result.isBold = style.isBold == true ? true : nil
        result.isItalic = style.isItalic == true ? true : nil
        if style.underline == true {
            result.underline = true
            result.underlineStyle = ["double", "wave"].contains(style.underlineStyle) ? style.underlineStyle : nil
        }
        if style.isDoubleStruckThrough == true {
            result.isDoubleStruckThrough = true
        } else if style.isStruckThrough == true {
            result.isStruckThrough = true
        }
        // Black is how Pages shows text of no colour.
        result.colorHex = style.colorHex.map { $0.uppercased() }.flatMap { $0 == "000000" ? nil : $0 }
        result.verticalAlignment = style.verticalAlignment == .baseline ? nil : style.verticalAlignment
        result.allCaps = style.allCaps == true ? true : nil
        result.smallCaps = result.allCaps == nil && style.smallCaps == true ? true : nil
        result.position = style.position == 0 || result.verticalAlignment != nil ? nil : style.position
        return result
    }

    /// What text in a paragraph style and a character style looks like, made or not.
    private mutating func runLook(_ paragraphStyle: UInt64?, _ characterStyle: UInt64?) -> RunStyle {
        let paragraphStyle = paragraphStyle.map { madeParagraphLooks[$0]?.parent ?? $0 }
        if let characterStyle, let made = madeCharacterProperties[characterStyle] {
            let base = paragraphStyle.map { converter.paragraphStyle($0).1 } ?? PagesCharacterProperties()
            return Self.comparable(base.overlaid(with: made).runStyle)
        }
        return Self.comparable(converter.runFormat(paragraphStyle: paragraphStyle, characterStyle: characterStyle).style)
    }

    /// The character style for text: the one it had, if it still looks as
    /// that does, or one that does, made if Pages has none.
    private mutating func characterStyle(
        for inline: Inline, paragraphStyle: UInt64?, candidate: UInt64??, known: [UInt64]
    ) -> UInt64? {
        var wanted = Self.comparable(inline.format.style)
        // A note's mark is raised however its text is set.
        let isNote = if case .note = inline.content { true } else { false }
        if isNote { wanted.verticalAlignment = nil }
        func looks(_ style: UInt64?) -> Bool {
            var look = runLook(paragraphStyle, style)
            if isNote { look.verticalAlignment = nil }
            // Text the document leaves to its paragraph takes the paragraph's font and size.
            if wanted.fontName == nil { look.fontName = nil }
            if wanted.fontSize == nil { look.fontSize = nil }
            return look == wanted
        }
        if let candidate, looks(candidate) { return candidate }
        let key = CharacterKey(paragraphStyle: paragraphStyle, style: wanted)
        if let found = foundCharacterStyles[key] { return found }
        var seen = Set<UInt64>()
        let styles: [UInt64?] = [nil] + (known + madeStyles.filter { $0.type == PagesReader.Types.characterStyle }.map(\.identifier))
            .filter { seen.insert($0).inserted }
        let found: UInt64?
        if let match = styles.first(where: looks) {
            found = match
        } else if let made = makeCharacterStyle(wanted, paragraphStyle: paragraphStyle, known: known) {
            found = made
        } else {
            found = candidate ?? nil
        }
        foundCharacterStyles[key] = .some(found)
        return found
    }

    /// The style character styles are variations of: Pages' style of no formatting.
    private func characterRoot(known: [UInt64]) -> UInt64? {
        if let style = known.first { return namedStyle(style) }
        return archive.objects(ofType: PagesReader.Types.characterStyle).first {
            $0.object.message.message(1)?.bool(4) != true
                && $0.object.message.message(1)?.string(2)?.contains("character-style-null") == true
        }?.identifier
    }

    /// A variation of Pages' style of no formatting that sets what the
    /// text has that its paragraph does not.
    private mutating func makeCharacterStyle(_ wanted: RunStyle, paragraphStyle: UInt64?, known: [UInt64]) -> UInt64? {
        guard let stylesheet, let parent = characterRoot(known: known) else { return nil }
        let baseCharacters = paragraphStyle.map { converter.paragraphStyle(madeParagraphLooks[$0]?.parent ?? $0).1 }
            ?? PagesCharacterProperties()
        let base = Self.comparable(baseCharacters.runStyle)
        var properties = ProtoMessage()
        func flag(_ value: Bool) -> ProtoMessage.Value { .varint(value ? 1 : 0) }
        let family = wanted.fontName ?? base.fontName
        if family != base.fontName || wanted.isBold != base.isBold || wanted.isItalic != base.isItalic {
            properties.append(1, flag(wanted.isBold == true))
            properties.append(2, flag(wanted.isItalic == true))
            let name = family.flatMap { Self.postScriptName(family: $0, bold: wanted.isBold == true, italic: wanted.isItalic == true) }
                ?? baseCharacters.fontName ?? family
            if let name { properties.append(5, .bytes(Array(name.utf8)[...])) }
        }
        if let size = wanted.fontSize, size != base.fontSize {
            properties.append(3, .fixed32(Float(Double(size) / 2).bitPattern))
        }
        if wanted.colorHex != base.colorHex {
            // Pages colours text with its fill, and keeps the colour as well for older versions.
            let color = Self.color(wanted.colorHex ?? "000000")
            var fill = ProtoMessage()
            fill.append(1, message: color)
            properties.append(7, message: color)
            properties.append(46, message: fill)
        }
        if wanted.verticalAlignment != base.verticalAlignment {
            properties.append(10, .varint(wanted.verticalAlignment == .superscript ? 1 : wanted.verticalAlignment == .subscript ? 2 : 0))
        }
        if wanted.underline != base.underline || wanted.underlineStyle != base.underlineStyle {
            let kind: UInt64 = wanted.underline != true ? 0 : wanted.underlineStyle == "double" ? 2 : wanted.underlineStyle == "wave" ? 3 : 1
            properties.append(11, .varint(kind))
        }
        if wanted.isStruckThrough != base.isStruckThrough || wanted.isDoubleStruckThrough != base.isDoubleStruckThrough {
            properties.append(12, .varint(wanted.isDoubleStruckThrough == true ? 2 : wanted.isStruckThrough == true ? 1 : 0))
        }
        if wanted.allCaps != base.allCaps || wanted.smallCaps != base.smallCaps {
            properties.append(13, .varint(wanted.allCaps == true ? 1 : wanted.smallCaps == true ? 2 : 0))
        }
        if wanted.position != base.position {
            properties.append(14, .fixed32(Float(Double(wanted.position ?? 0) / 2).bitPattern))
        }
        guard !properties.fields.isEmpty else { return nil }

        let key = ProtoMessage.reference(parent).encoded + properties.encoded
        if let made = madeCharacterStyles[key] { return made }
        var style = ProtoMessage()
        style.append(1, message: Self.variation(of: parent, in: stylesheet))
        style.append(10, .varint(UInt64(properties.fields.count)))
        style.append(11, message: properties)
        let identifier = nextIdentifier()
        madeStyles.append((identifier, PagesReader.Types.characterStyle, style, parent))
        madeCharacterStyles[key] = identifier
        madeCharacterProperties[identifier] = PagesCharacterProperties(properties)
        return identifier
    }

    /// The PostScript name of a family's face, bold or italic as asked, if it is installed.
    private static func postScriptName(family: String, bold: Bool, italic: Bool) -> String? {
        #if canImport(CoreText)
        let font = CTFontCreateWithName(family as CFString, 12, nil)
        guard (CTFontCopyFamilyName(font) as String).caseInsensitiveCompare(family) == .orderedSame else { return nil }
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        let face = traits.isEmpty ? font : CTFontCreateCopyWithSymbolicTraits(font, 12, nil, traits, [.traitBold, .traitItalic]) ?? font
        return CTFontCopyPostScriptName(face) as String
        #else
        // No fonts to ask: the base style's face, or the family itself, is named instead.
        return nil
        #endif
    }

    // MARK: Made styles

    private mutating func nextIdentifier() -> UInt64 {
        lastIdentifier += 1
        return lastIdentifier
    }

    /// Adds the styles made to the stylesheet, which lists every style and
    /// the variations of each, and tells the package about them.
    private mutating func registerMadeStyles() throws {
        guard !madeStyles.isEmpty, let stylesheet, let path = archive.locations[stylesheet] else { return }
        var file = try file(at: path)
        for made in madeStyles {
            file.append(
                made.identifier, type: UInt64(made.type), version: file.version(ofType: UInt64(made.type)) ?? [1, 0, 5],
                message: made.message, references: [made.parent]
            )
        }
        guard var sheet = file.message(stylesheet) else { throw IWorkError.corrupt("stylesheet") }
        sheet.replace(1, withMessages: sheet.messages(1) + madeStyles.map { ProtoMessage.reference($0.identifier) })
        var families = sheet.messages(5)
        for made in madeStyles {
            if let index = families.firstIndex(where: { $0.reference(1) == made.parent }) {
                families[index].append(2, message: .reference(made.identifier))
            } else {
                var family = ProtoMessage()
                family.append(1, message: .reference(made.parent))
                family.append(2, message: .reference(made.identifier))
                families.append(family)
            }
        }
        sheet.replace(5, withMessages: families)
        file.replace(stylesheet, with: sheet, references: file.references(stylesheet) + madeStyles.map(\.identifier))
        archives[path] = file
        try updateMetadata(addedTo: path)
    }

    /// Tells the package's metadata of the objects added: the last
    /// identifier in use, and that the body's component refers to them in another.
    private mutating func updateMetadata(addedTo path: String, annotations: [UInt64]? = nil) throws {
        guard let identifier = archive.objects(ofType: Self.packageMetadataType).first?.identifier,
              let metadataPath = archive.locations[identifier],
              var metadata = try file(at: metadataPath).message(identifier) else { return }
        metadata.set(1, .varint(lastIdentifier))
        let bodyPath = body.storage.flatMap { archive.locations[$0] }
        func componentPath(_ component: ProtoMessage) -> String? {
            (component.string(3) ?? component.string(2)).map { "Index/\($0).iwa" }
        }
        var components = metadata.messages(3)
        let target = components.first { componentPath($0) == path }?.uint(1)
        if let target, bodyPath != path, let index = components.firstIndex(where: { componentPath($0) == bodyPath }) {
            for id in annotations ?? madeStyles.map(\.identifier) {
                var reference = ProtoMessage()
                reference.append(1, .varint(target))
                reference.append(2, .varint(id))
                components[index].append(6, message: reference)
            }
            metadata.replace(3, withMessages: components)
        }
        var file = try file(at: metadataPath)
        file.replace(identifier, with: metadata, references: file.references(identifier))
        archives[metadataPath] = file
    }

    // MARK: Page setup

    /// Writes the page's size and margins, if they changed.
    private mutating func writePageSetup() throws -> Bool {
        let setup = document.pageSetup
        guard let source = body.original?.document else { return false }
        guard let changes = PagesWriter.numberingChanges(document, over: source) else {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }
        for (id, start) in changes {
            guard var section = archive[id]?.message else { throw IWorkError.notAnIWorkDocument }
            section.set(21, .varint(start == nil ? 0 : 1))
            if let start { section.set(22, .varint(UInt64(start))) }
            else { section.remove(22) }
            try replacePreservingReferences(id, section)
        }
        let original = source.pageSetup
        guard PagesWriter.setupFields.contains(where: { setup[keyPath: $0.1] != original[keyPath: $0.1] }) else {
            return !changes.isEmpty
        }
        guard let entry = archive.objects(ofType: PagesReader.Types.document).first,
              let path = archive.locations[entry.identifier] else { throw IWorkError.notAnIWorkDocument }
        let identifier = entry.identifier
        let resized = setup.width != original.width || setup.height != original.height
        var root = entry.object.message
        for (field, key) in PagesWriter.setupFields {
            let value = setup[keyPath: key]
            if value != original[keyPath: key] || (resized && field <= 31 && !root.has(field)) {
                root.set(field, .fixed32(Float(Double(value) / 20).bitPattern))
            }
        }
        var file = try file(at: path)
        file.replace(identifier, with: root, references: file.references(identifier))
        archives[path] = file
        return true
    }
}

extension PagesBodyWriter {
    private mutating func writeMedia(_ media: PagesPicture, replacing previous: [UInt64], object: UInt64, path: String) throws -> UInt64 {
        guard let identifier = archive.objects(ofType: Self.packageMetadataType).first?.identifier,
              let metadataPath = archive.locations[identifier],
              var metadata = try file(at: metadataPath).message(identifier) else { throw IWorkError.notAnIWorkDocument }
        var components = metadata.messages(3)
        var assets = metadata.messages(4)
        guard let index = components.firstIndex(where: { ($0.string(3) ?? $0.string(2)).map { "Index/\($0).iwa" } == path }),
              let primary = previous.first, let largest = assets.map({ $0.uint(1) }).max() else { throw IWorkError.notAnIWorkDocument }
        var references = components[index].messages(7)
        guard var replacement = references.first(where: { $0.uint(1) == primary }) else { throw IWorkError.notAnIWorkDocument }
        let file = try file(at: path)
        let elsewhere = Set(components.indices.filter { $0 != index }.flatMap { components[$0].messages(7).map { $0.uint(1) } })
        let linked = Set(file.objects.filter { $0.identifier != object }.flatMap { $0.header.messages(2).flatMap { $0.uints(6) } })
        let ids = Set(previous)
        var obsolete = Set<UInt64>()
        for i in references.indices.reversed() {
            let id = references[i].uint(1)
            guard ids.contains(id) else { continue }
            let owners = references[i].messages(2)
            let remaining = owners.filter { $0.uint(1) != object }
            if linked.contains(id) || !remaining.isEmpty {
                if owners.count != remaining.count { references[i].replace(2, withMessages: remaining) }
            } else {
                references.remove(at: i)
                if !elsewhere.contains(id) { obsolete.insert(id) }
            }
        }

        let asset: UInt64
        if obsolete.contains(primary) {
            asset = primary
        } else {
            guard largest < UInt64.max else { throw IWorkError.notAnIWorkDocument }
            asset = largest + 1
        }
        replacement.set(1, .varint(asset))
        if replacement.has(2) {
            replacement.replace(2, withMessages: replacement.messages(2).filter { $0.uint(1) == object })
        }
        references.append(replacement)
        components[index].replace(7, withMessages: references)
        metadata.replace(3, withMessages: components)

        func filename(_ record: ProtoMessage) -> String? { record.string(4) ?? record.string(3) }
        let discarded = Set(assets.filter { obsolete.contains($0.uint(1)) }.compactMap(filename))
        assets.removeAll { obsolete.contains($0.uint(1)) }
        for old in discarded.subtracting(assets.compactMap(filename)) where !old.isEmpty {
            files["Data/" + old] = nil
        }
        let name = "Picture-\(asset).\(media.fileExtension)"
        let target = "Data/" + name
        guard files[target] == nil else { throw IWorkError.corrupt(target) }
        var info = ProtoMessage()
        info.set(1, .varint(asset))
        info.set(2, .bytes(media.digest[...]))
        info.set(3, .bytes(Array("Picture.\(media.fileExtension)".utf8)[...]))
        info.set(4, .bytes(Array(name.utf8)[...]))
        info.set(18, .varint(UInt64(media.data.count)))
        var dimensions = ProtoMessage()
        dimensions.set(1, message: media.size)
        var properties = ProtoMessage()
        properties.set(100, message: dimensions)
        info.set(10, message: properties)
        assets.append(info)
        metadata.replace(4, withMessages: assets)
        try replacePreservingReferences(identifier, metadata)
        files[target] = media.data
        return asset
    }
}

extension PagesBodyWriter {
    private mutating func current(_ id: UInt64) throws -> ProtoMessage {
        guard let path = archive.locations[id], let message = try file(at: path).message(id) else { throw IWorkError.notAnIWorkDocument }
        return message
    }

    private mutating func writeGrid(_ grid: PagesWriter.GridEdit, table: Table) throws {
        var model = try current(grid.model)
        guard var store = model.message(4), let rowHeaders = store.message(1)?.reference(2),
              let columnHeaders = store.reference(2), let storage = store.message(3),
              let stringsID = store.reference(4) else { throw IWorkError.notAnIWorkDocument }
        if model.uint(10) != grid.headerColumns {
            model.set(10, .varint(UInt64(grid.headerColumns)))
            if grid.headerColumns == 0 { model.remove(13) }
        }
        if model.uint(11) != grid.footerRows { model.set(11, .varint(UInt64(grid.footerRows))) }
        if model.uint(9) != grid.headerRows {
            model.set(9, .varint(UInt64(grid.headerRows)))
            if grid.headerRows == 0 { model.remove(12) }
            if grid.headerOnly {
                try replacePreservingReferences(grid.model, model)
                return
            }
        }
        if let merges = grid.merges { try Self.writeMerges(merges, model: &model) }
        if let moved = grid.formulas, let id = store.reference(6) {
            var list = try current(id)
            let keys = moved.entries.keys.sorted()
            list.replace(3, withMessages: keys.compactMap { moved.entries[$0] })
            list.set(2, .varint(max(list.uint(2), (keys.last ?? 0) + 1)))
            try replacePreservingReferences(id, list)
        }
        let entries = storage.messages(1).sorted { $0.uint(1) < $1.uint(1) }
        let tiles = entries.compactMap { $0.reference(2) }
        let source = try tiles.flatMap { try current($0).messages(5) }
        guard !tiles.isEmpty, tiles.count == entries.count, source.count == model.uint(6) else {
            throw IWorkError.notAnIWorkDocument
        }
        var strings = try current(stringsID)
        let largest = strings.messages(3).map { $0.uint(1) }.max() ?? 0
        guard largest < UInt32.max else { throw IWorkError.notAnIWorkDocument }
        var key = max(strings.uint(2), largest + 1)
        var rows: [ProtoMessage] = []
        for (index, previous) in grid.rows.enumerated() {
            var row = source[previous ?? 0]
            row.set(1, .varint(UInt64(index % 256)))
            var cells = Array<UUID?>(repeating: nil, count: grid.columns.count)
            for (start, cell) in zip(TableEditing.gridStarts(of: table.rows[index]), table.rows[index].cells) {
                cells[start] = cell.id
            }
            let keys = try cells.map { cell -> UInt64? in
                guard let cell, let text = grid.strings[cell] else { return nil }
                guard key < UInt32.max else { throw IWorkError.notAnIWorkDocument }
                var entry = ProtoMessage()
                entry.set(1, .varint(key))
                entry.set(2, .varint(1))
                entry.set(3, .bytes(Array(text.utf8)[...]))
                strings.append(3, message: entry)
                key += 1
                return key - 1
            }
            let styles = cells.map { $0.flatMap { grid.fills[$0] } }
            let numbers = cells.indices.map { grid.additions[.init(row: index, column: $0)] }
            let columns = grid.columns.map { column -> Int? in
                guard let previous, let column, !grid.cleared.contains(.init(row: previous, column: column)) else { return nil }
                return column
            }
            for field in [3, 6] where row.has(field) {
                try Self.rebuildRow(&row, field: field, columns: columns, keys: keys, styles: styles, numbers: numbers, grid: grid, index: index)
            }
            rows.append(row)
        }
        if !grid.strings.isEmpty {
            strings.set(2, .varint(key))
            try replacePreservingReferences(stringsID, strings)
        }
        try releaseCells(in: source, grid: grid, store: store, oldWidth: Int(clamping: model.uint(7)))
        if !grid.fills.isEmpty, let id = store.reference(5) {
            var styles = try current(id)
            var entries = styles.messages(3)
            let counts = Dictionary(grouping: grid.fills.values, by: { $0 })
            for i in entries.indices {
                if let uses = counts[entries[i].uint(1)] {
                    let total = entries[i].uint(2).addingReportingOverflow(UInt64(uses.count))
                    guard !total.overflow else { throw IWorkError.notAnIWorkDocument }
                    entries[i].set(2, .varint(total.partialValue))
                }
            }
            styles.replace(3, withMessages: entries)
            try replacePreservingReferences(id, styles)
        }
        let tileCount = (rows.count + 255) / 256
        guard let modelPath = archive.locations[grid.model] else { throw IWorkError.notAnIWorkDocument }
        var refs = try file(at: modelPath).references(grid.model)
        var output = tiles
        if tileCount != tiles.count {
            output = try resizeTiles(tiles, count: tileCount, modelPath: modelPath, store: &store, refs: &refs)
            model.set(4, message: store)
        }
        for (index, id) in output.enumerated() {
            let start = index * 256
            let chunk = Array(rows[start..<min(start + 256, rows.count)])
            let path = try tilePath(id)
            var file = try file(at: path)
            guard var tile = file.message(id) else { throw IWorkError.notAnIWorkDocument }
            tile.set(4, .varint(UInt64(chunk.count)))
            tile.replace(5, withMessages: chunk)
            file.replace(id, with: tile, references: file.references(id))
            archives[path] = file
        }
        try writeHeaders(rowHeaders, order: grid.rows, count: grid.columns.count, widths: nil)
        try writeHeaders(columnHeaders, order: grid.columns, count: grid.rows.count, widths: grid.widths)
        if let id = model.reference(46) {
            var ids = try current(id)
            try Self.extendIDs(&ids, field: 1, order: grid.columns)
            try Self.extendIDs(&ids, field: 4, order: grid.rows)
            try replacePreservingReferences(id, ids)
        }
        if let id = model.reference(49) { try writeStrokes(id, grid: grid) }
        let added = rows.count - source.count
        model.set(6, .varint(UInt64(rows.count)))
        model.set(7, .varint(UInt64(grid.columns.count)))
        try replace(grid.model, with: model, references: refs)
        if let (id, info) = archive.objects(ofType: PagesReader.Types.tableInfo).first(where: { $0.object.message.reference(2) == grid.model }),
           var drawable = info.message.message(1), var geometry = drawable.message(1), var size = geometry.message(2) {
            var message = info.message
            let defaultHeight = max(1, model.float(16) ?? 20)
            let height = max(Double(rows.count), (size.float(2) ?? Double(source.count) * defaultHeight) + Double(added) * defaultHeight)
            size.set(1, .fixed32(Float(Double(grid.widths.reduce(0, +)) / 20).bitPattern))
            size.set(2, .fixed32(Float(height).bitPattern))
            geometry.set(2, message: size)
            drawable.set(1, message: geometry)
            message.set(1, message: drawable)
            try replacePreservingReferences(id, message)
        }
    }

    private func tilePath(_ id: UInt64) throws -> String {
        if let path = archive.locations[id] { return path }
        let path = "Index/Tables/Tile-\(id).iwa"
        guard archives[path] != nil else { throw IWorkError.notAnIWorkDocument }
        return path
    }

    private mutating func resizeTiles(_ tiles: [UInt64], count: Int, modelPath: String,
                                      store: inout ProtoMessage, refs: inout [UInt64]) throws -> [UInt64] {
        guard var storage = store.message(3),
              let metadataID = archive.objects(ofType: Self.packageMetadataType).first?.identifier,
              let metadataPath = archive.locations[metadataID], var metadata = try file(at: metadataPath).message(metadataID),
              let prototype = tiles.first, let source = archive[prototype]?.message else { throw IWorkError.notAnIWorkDocument }
        var components = metadata.messages(3)
        func path(_ item: ProtoMessage) -> String { "Index/" + (item.string(3) ?? item.string(2) ?? "") + ".iwa" }
        guard let owner = components.firstIndex(where: { path($0) == modelPath }),
              let template = components.first(where: { $0.uint(1) == prototype && $0.string(2) == "Tables/Tile" })
        else { throw IWorkError.notAnIWorkDocument }
        var links = components[owner].messages(6)
        var result = Array(tiles.prefix(count))
        let retired = Set(tiles.dropFirst(count))
        if !retired.isEmpty {
            for i in components.indices where i != owner {
                guard !components[i].messages(6).contains(where: { retired.contains($0.uint(1)) }) else { throw IWorkError.notAnIWorkDocument }
            }
            for id in retired {
                let location = try tilePath(id)
                guard let component = components.first(where: { $0.uint(1) == id }), path(component) == location,
                      try file(at: location).objects.map(\.identifier) == [id] else { throw IWorkError.notAnIWorkDocument }
                archives[location] = nil
                files[location] = nil
            }
            refs.removeAll { retired.contains($0) }
            links.removeAll { retired.contains($0.uint(1)) }
        }
        let version = try file(at: tilePath(prototype)).version(ofType: 6002) ?? [1]
        while result.count < count {
            guard lastIdentifier < UInt64.max else { throw IWorkError.notAnIWorkDocument }
            let id = nextIdentifier()
            let name = "Tables/Tile-\(id)"
            let location = "Index/\(name).iwa"
            guard files[location] == nil, archives[location] == nil else { throw IWorkError.corrupt(location) }
            var component = template
            component.set(1, .varint(id))
            component.set(3, .bytes(Array(name.utf8)[...]))
            components.append(component)
            var file = try IWorkArchiveFile(Data(), name: location)
            var tile = source
            tile.remove(5)
            file.append(id, type: 6002, version: version, message: tile, references: [])
            archives[location] = file
            links.append(.reference(id))
            refs.append(id)
            result.append(id)
        }
        components[owner].replace(6, withMessages: links)
        components.removeAll { retired.contains($0.uint(1)) }
        metadata.replace(3, withMessages: components)
        metadata.set(1, .varint(lastIdentifier))
        try replacePreservingReferences(metadataID, metadata)
        var entries = storage.messages(1).sorted { $0.uint(1) < $1.uint(1) }
        entries = Array(entries.prefix(count))
        while entries.count < count {
            var entry = ProtoMessage()
            entry.set(1, .varint(UInt64(entries.count)))
            entry.set(2, message: .reference(result[entries.count]))
            entries.append(entry)
        }
        storage.replace(1, withMessages: entries)
        store.set(3, message: storage)
        return result
    }

    private static func rebuildRow(_ row: inout ProtoMessage, field: Int, columns: [Int?], keys: [UInt64?], styles: [UInt64?], numbers: [Decimal?],
                                   grid: PagesWriter.GridEdit, index: Int) throws {
        guard let data = row.bytes(field), let offsets = row.bytes(field + 1) else { throw IWorkError.notAnIWorkDocument }
        let old = Array(data), positions = Array(offsets)
        let scale = row.bool(8) == true ? 4 : 1
        var ranges: [Int: Range<Int>] = [:]
        var end = old.count
        for i in (0..<(positions.count / 2)).reversed() {
            let offset = Int(positions[2 * i]) | Int(positions[2 * i + 1]) << 8
            if offset == 0xffff { continue }
            let start = offset * scale
            guard start < end else { throw IWorkError.notAnIWorkDocument }
            ranges[i] = start..<end
            end = start
        }
        var bytes: [UInt8] = []
        var updated = [UInt8](repeating: 255, count: max(positions.count, columns.count * 2))
        var count = 0
        for (i, column) in columns.enumerated() {
            let start = bytes.count
            let address = PagesNumbers.Position(row: index, column: i)
            if field == 6, grid.emptied.contains(address) {
                guard let column, let range = ranges[column], range.count >= 28 else { throw IWorkError.notAnIWorkDocument }
                var record = Array(old[range])
                record[1] = 0
                record[8] &= ~1
                record.removeSubrange(12..<28)
                bytes += record
            } else if field == 6, let column, let range = ranges[column], range.count >= 12, old[range.lowerBound + 1] == 0,
                      numbers[i] != nil || keys[i] != nil {
                var record = Array(old[range])
                if let value = numbers[i], let encoded = PagesNumbers.encode(value) {
                    record[1] = grid.currencies.contains(address) ? 10 : 2
                    record[8] |= 1
                    record.insert(contentsOf: encoded, at: 12)
                } else if let key = keys[i] {
                    record[1] = 3
                    record[8] |= 8
                    record.insert(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: key >> (8 * $0)) }, at: 12)
                } else { throw IWorkError.notAnIWorkDocument }
                bytes += record
            } else if let value = numbers[i], let encoded = PagesNumbers.encode(value) {
                if field == 3 {
                    bytes += [4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
                } else if let column, let range = ranges[column], range.count >= 16, old[range.lowerBound + 1] == 3,
                          old[range.lowerBound + 8] & 31 == 8 {
                    var record = Array(old[range])
                    record[1] = 2
                    record[8] = (record[8] & ~8) | 1
                    record.replaceSubrange(12..<16, with: encoded)
                    bytes += record
                } else {
                    bytes += [5, 2, 0, 0, 0, 0, 0, 0, styles[i] == nil ? 1 : 33, 0, 0, 0]
                    bytes += encoded
                    if let style = styles[i] {
                        for n in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: style >> (8 * n))) }
                    }
                }
            } else if let key = keys[i] {
                if field == 3 {
                    bytes += [4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
                } else {
                    bytes += [5, 3, 0, 0, 0, 0, 0, 0, styles[i] == nil ? 8 : 40, 0, 0, 0]
                    for value in [key, styles[i]].compactMap({ $0 }) {
                        for n in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * n))) }
                    }
                }
            } else if let column, let range = ranges[column] {
                bytes += old[range]
            } else { continue }
            let offset = start / scale
            guard start.isMultiple(of: scale), offset < 0xffff else { throw IWorkError.notAnIWorkDocument }
            updated[2 * i] = UInt8(truncatingIfNeeded: offset)
            updated[2 * i + 1] = UInt8(offset >> 8)
            count += 1
        }
        row.set(2, .varint(UInt64(count)))
        row.set(field, .bytes(bytes[...]))
        row.set(field + 1, .bytes(updated[...]))
    }

    private mutating func writeHeaders(_ id: UInt64, order: [Int?], count: Int, widths: [Int]?) throws {
        var bucket = try current(id)
        let headers = bucket.messages(2)
        var result: [ProtoMessage] = []
        for (index, previous) in order.enumerated() {
            var header = previous.map { headers[$0] } ?? ProtoMessage()
            header.set(1, .varint(UInt64(index)))
            if let widths { header.set(2, .fixed32((Float(widths[index]) / 20).bitPattern)) }
            if previous == nil {
                if widths == nil { header.set(2, .fixed32(0)) }
                header.set(3, .varint(0))
            }
            header.set(4, .varint(UInt64(count)))
            result.append(header)
        }
        bucket.replace(2, withMessages: result)
        try replacePreservingReferences(id, bucket)
    }

    private static func extendIDs(_ ids: inout ProtoMessage, field: Int, order: [Int?]) throws {
        let previous = ids.messages(field)
        guard order.contains(nil) || previous.count != order.count else { return }
        let lookup = ids.uints(field + 2)
        var indexed: [(Int, ProtoMessage)] = []
        for (index, old) in order.enumerated() {
            if let old {
                guard lookup.indices.contains(old), lookup[old] < previous.count else { throw IWorkError.notAnIWorkDocument }
                indexed.append((index, previous[Int(lookup[old])]))
            } else {
                var uid = ProtoMessage()
                let bytes = withUnsafeBytes(of: UUID().uuid) { Array($0) }
                for i in 0...1 {
                    let value = bytes[(8 * i)..<(8 * i + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    uid.set(i + 1, .varint(value))
                }
                indexed.append((index, uid))
            }
        }
        indexed.sort { ($0.1.uint(2), $0.1.uint(1)) < ($1.1.uint(2), $1.1.uint(1)) }
        var inverse = Array(repeating: UInt64(0), count: indexed.count)
        for (i, pair) in indexed.enumerated() { inverse[pair.0] = UInt64(i) }
        ids.replace(field, withMessages: indexed.map { $0.1 })
        ids.replace(field + 1, with: indexed.map { .varint(UInt64($0.0)) })
        ids.replace(field + 2, with: inverse.map { .varint($0) })
    }

    private mutating func writeStrokes(_ id: UInt64, grid: PagesWriter.GridEdit) throws {
        guard let path = archive.locations[id] else { throw IWorkError.notAnIWorkDocument }
        var sidecar = try current(id)
        var refs = try file(at: path).references(id)
        let before = lastIdentifier
        var retired = Set<UInt64>()
        func inherited(_ order: [Int?]) -> [Int] {
            var source = order.compactMap { $0 }.first ?? 0
            return order.map { index in
                if let index { source = index }
                return source
            }
        }
        for field in 4...7 {
            let order = field < 6 ? grid.columns : grid.rows
            let along = inherited(field < 6 ? grid.rows : grid.columns)
            var layers: [Int: UInt64] = [:]
            for reference in sidecar.messages(field) {
                let layer = reference.uint(1)
                guard let object = archive[layer], object.type == 6306 else { throw IWorkError.notAnIWorkDocument }
                layers[Int(clamping: object.message.uint(1))] = layer
            }
            var updated: [ProtoMessage] = []
            for (index, source) in inherited(order).enumerated() {
                guard let original = layers[source], var layer = archive[original]?.message else { continue }
                var runs: [ProtoMessage] = []
                for var run in layer.messages(2) {
                    let start = run.uint(1)
                    let length = run.uint(2)
                    let covered = along.indices.filter { along[$0] >= start && UInt64(along[$0]) - start < length }
                    guard let first = covered.first else { continue }
                    run.set(1, .varint(UInt64(first)))
                    run.set(2, .varint(UInt64(covered.count)))
                    runs.append(run)
                }
                layer.set(1, .varint(UInt64(index)))
                layer.replace(2, withMessages: runs)
                if order[index] != nil {
                    try replacePreservingReferences(original, layer)
                    updated.append(.reference(original))
                } else {
                    guard lastIdentifier < UInt64.max else { throw IWorkError.notAnIWorkDocument }
                    let new = nextIdentifier()
                    var file = try file(at: path)
                    file.append(new, type: 6306, version: file.version(ofType: 6306) ?? [1], message: layer, references: file.references(original))
                    archives[path] = file
                    updated.append(.reference(new))
                    refs.append(new)
                }
            }
            retired.formUnion(Set(layers.values).subtracting(updated.map { $0.uint(1) }))
            sidecar.replace(field, withMessages: updated)
        }
        sidecar.set(2, .varint(UInt64(grid.columns.count)))
        sidecar.set(3, .varint(UInt64(grid.rows.count)))
        for field in 4...7 { retired.subtract(sidecar.messages(field).map { $0.uint(1) }) }
        refs.removeAll { retired.contains($0) }
        try replace(id, with: sidecar, references: refs)
        try removeUnused(retired, in: path)
        if before != lastIdentifier { try updateMetadata(addedTo: path) }
    }
}

extension PagesBodyWriter {
    private mutating func removeUnused(_ ids: Set<UInt64>, in path: String) throws {
        guard !ids.isEmpty else { return }
        var candidates = ids
        if let metadata = archive.objects(ofType: Self.packageMetadataType).first?.object.message {
            for component in metadata.messages(3) {
                candidates.remove(component.uint(1))
                candidates.subtract(component.messages(6).map { $0.uint(2) })
            }
        }
        var file = try file(at: path)
        file.removeUnreferenced(candidates)
        archives[path] = file
    }

    private mutating func releaseCells(in rows: [ProtoMessage], grid: PagesWriter.GridEdit, store: ProtoMessage, oldWidth: Int) throws {
        let retainedRows = Set(grid.rows.compactMap { $0 })
        let retainedColumns = Set(grid.columns.compactMap { $0 })
        guard !grid.cleared.isEmpty || !grid.converted.isEmpty || retainedRows.count < rows.count || retainedColumns.count < oldWidth else { return }
        var used: [Int: [UInt64: UInt64]] = [:]
        var dropped: [Int: [UInt64: UInt64]] = [:]
        for (r, row) in rows.enumerated() {
            guard let data = row.bytes(6), let offsets = row.bytes(7) else { throw IWorkError.notAnIWorkDocument }
            for c in 0..<min(oldWidth, offsets.count / 2) {
                let at = offsets.startIndex + 2 * c
                let offset = Int(offsets[at]) | Int(offsets[at + 1]) << 8
                guard offset != 0xffff else { continue }
                let start = offset * (row.bool(8) == true ? 4 : 1)
                guard start < data.count, let cell = PagesConverter.CellValue(newStorage: data[(data.startIndex + start)...]) else {
                    throw IWorkError.notAnIWorkDocument
                }
                let kept = retainedRows.contains(r) && retainedColumns.contains(c) && !grid.cleared.contains(.init(row: r, column: c))
                for (field, key) in [(4, cell.stringKey), (17, cell.richKey), (5, cell.styleKey), (5, cell.textStyleKey)] {
                    guard let key else { continue }
                    if kept && !(field == 4 && grid.converted.contains(.init(row: r, column: c))) { used[field, default: [:]][key, default: 0] += 1 }
                    else { dropped[field, default: [:]][key, default: 0] += 1 }
                }
            }
        }
        for (field, counts) in dropped {
            guard let id = store.reference(field), let path = archive.locations[id] else { throw IWorkError.notAnIWorkDocument }
            var list = try current(id)
            var kept: [ProtoMessage] = []
            var payloads = Set<UInt64>()
            for var entry in list.messages(3) {
                let key = entry.uint(1)
                if let count = counts[key] {
                    let previous = entry.uint(2)
                    let remaining = max(used[field]?[key] ?? 0, previous - min(previous, count))
                    if remaining == 0 && field != 5 {
                        if field == 17, let payload = entry.reference(9) { payloads.insert(payload) }
                        continue
                    }
                    entry.set(2, .varint(remaining))
                }
                kept.append(entry)
            }
            list.replace(3, withMessages: kept)
            payloads.subtract(kept.compactMap { $0.reference(9) })
            let references = try file(at: path).references(id).filter { !payloads.contains($0) }
            try replace(id, with: list, references: references)
            let storage = Set(payloads.compactMap { archive[$0]?.message.reference(1) })
            try removeUnused(payloads, in: path)
            try removeUnused(storage, in: path)
        }
    }
}

extension PagesWriter {
    struct Merge: Equatable {
        let top: Int
        var bottom: Int
        let left: Int
        let right: Int
    }

    private static func mergeRanges(_ table: Table) -> [Merge]? {
        var ranges: [Merge] = []
        var active: [Int: Int] = [:]
        for (r, row) in table.rows.enumerated() {
            var c = 0
            var next: [Int: Int] = [:]
            for cell in row.cells {
                guard cell.gridSpan > 0, cell.gridSpan <= table.gridColumns.count - c else { return nil }
                let right = c + cell.gridSpan - 1
                if cell.verticalMerge == .continue {
                    guard let index = active[c], ranges[index].right == right else { return nil }
                    ranges[index].bottom = r
                    next[c] = index
                } else if cell.gridSpan > 1 || cell.verticalMerge == .restart {
                    if cell.verticalMerge == .restart { next[c] = ranges.count }
                    ranges.append(Merge(top: r, bottom: r, left: c, right: right))
                }
                c = right + 1
            }
            guard c == table.gridColumns.count else { return nil }
            active = next
        }
        return ranges.filter { $0.top != $0.bottom || $0.left != $0.right }
    }
}

extension PagesBodyWriter {
    private static func writeMerges(_ ranges: [PagesWriter.Merge], model: inout ProtoMessage) throws {
        guard var owner = model.message(47), var store = owner.message(2),
              let name = model.string(1), let uuid = UUID(uuidString: name) else { throw IWorkError.notAnIWorkDocument }
        var table = ProtoMessage(), reference = ProtoMessage(), sticky = ProtoMessage()
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        for i in 0..<4 {
            let word = bytes[(4 * i)..<(4 * i + 4)].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            table.set(i + 2, .varint(word))
            sticky.set(i + 1, .varint(1))
        }
        reference.set(1, message: table)
        func span(_ start: Int, _ end: Int) -> ProtoMessage {
            var pair = ProtoMessage()
            pair.set(1, .varint(UInt64(start)))
            if start != end { pair.set(2, .varint(UInt64(end))) }
            return pair
        }
        var entries: [ProtoMessage] = []
        for (index, region) in ranges.enumerated() {
            var range = ProtoMessage(), node = ProtoMessage(), function = ProtoMessage()
            range.set(3, message: span(region.left, region.right))
            range.set(4, message: span(region.top, region.bottom))
            range.set(5, .varint(1))
            node.set(1, .varint(67))
            node.set(28, message: reference)
            node.set(33, message: sticky)
            node.set(40, message: range)
            function.set(1, .varint(16))
            function.set(2, .varint(168))
            function.set(3, .varint(1))
            var nodes = ProtoMessage(), formula = ProtoMessage(), entry = ProtoMessage()
            nodes.replace(1, withMessages: [node, function])
            formula.set(1, message: nodes)
            entry.set(1, .varint(UInt64(index)))
            entry.set(2, message: formula)
            entries.append(entry)
        }
        store.set(2, .varint(UInt64(entries.count)))
        store.replace(3, withMessages: entries)
        owner.set(2, message: store)
        model.set(47, message: owner)
    }
}
