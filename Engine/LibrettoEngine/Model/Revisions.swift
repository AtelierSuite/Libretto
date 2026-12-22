import Foundation

/// Accepting and rejecting tracked changes across a document.
///
/// Accepting keeps what an insertion added and lets a deletion go; rejecting
/// does the opposite. A paragraph mark that goes joins its paragraph to the
/// next, which, as in Word, keeps the next paragraph's formatting. Formatting
/// changes, kept in the properties as `w:rPrChange` and `w:pPrChange`, are
/// accepted by dropping the record and rejected by restoring what it records.
public enum Revisions: Sendable {
    public static func resolve(_ blocks: [Block], accept: Bool, styles: StyleSheet = StyleSheet()) -> [Block] {
        var result: [Block] = []
        var joining: Paragraph?
        func flushJoining() {
            if let paragraph = joining { result.append(.paragraph(paragraph)) }
            joining = nil
        }
        for block in blocks {
            switch block {
            case .paragraph(var paragraph):
                let before = paragraph
                paragraph.leadingXML.removeAll(where: isMoveMarker)
                resolveFieldNumbers(&paragraph.inlines, accept: accept)
                paragraph.inlines = resolve(paragraph.inlines, accept: accept, colors: styles.themeColors)
                resolveFormatting(of: &paragraph, accept: accept, colors: styles.themeColors)
                resolveStructure(of: &paragraph, accept: accept)
                if let previous = joining {
                    paragraph.inlines = previous.inlines + paragraph.inlines
                    joining = nil
                }
                var markGoes = false
                if let mark = paragraph.markRevision {
                    paragraph.markRevision = nil
                    markGoes = accept != mark.kind.adds
                }
                if paragraph != before { paragraph.originalXML = nil }
                if markGoes {
                    joining = paragraph
                } else {
                    result.append(.paragraph(paragraph))
                }
            case .table(var table):
                flushJoining()
                table.leadingXML.removeAll(where: isMoveMarker)
                resolveTable(&table, accept: accept, styles: styles)
                guard !table.rows.isEmpty else { continue }
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        table.rows[row].cells[cell].blocks = resolve(table.rows[row].cells[cell].blocks, accept: accept, styles: styles)
                        // A cell must still end in a paragraph.
                        if case .paragraph = table.rows[row].cells[cell].blocks.last {} else {
                            table.rows[row].cells[cell].blocks.append(.paragraph(Paragraph()))
                        }
                    }
                }
                result.append(.table(table))
            case .preserved(var kept):
                flushJoining()
                kept.leadingXML.removeAll(where: isMoveMarker)
                result.append(.preserved(kept))
            }
        }
        flushJoining()
        return result
    }

    /// Keeps what stays of a run of inlines, no longer marked as changed.
    public static func resolve(_ inlines: [Inline], accept: Bool, colors: [String: String] = [:]) -> [Inline] {
        inlines.compactMap { inline in
            var inline = inline
            if case .paragraphChild(let xml, _) = inline.content, isMoveMarker(xml) { return nil }
            if let revision = inline.revision {
                guard accept == revision.kind.adds else { return nil }
                inline.revision = nil
            }
            if let xml = inline.format.preservedPropertiesXML, xml.contains("rPrChange"),
               let resolved = resolvedRunProperties(xml, accept: accept, colors: colors) {
                inline.format = resolved
            }
            return inline
        }
    }

    /// Whether anything in the blocks is a tracked change.
    public static func contains(_ blocks: [Block]) -> Bool {
        blocks.contains { block in
            if block.leadingXML.contains(where: isMoveMarker) { return true }
            switch block {
            case .paragraph(let paragraph):
                if paragraph.section?.preservedXML?.contains("sectPrChange") == true ||
                    paragraph.preservedPropertiesXML?.contains("numberingChange") == true ||
                    paragraph.inlines.contains(where: {
                        if case .runChild(let xml, _) = $0.content { return xml.contains("numberingChange") }
                        if case .paragraphChild(let xml, _) = $0.content { return isMoveMarker(xml) }
                        return false
                    }) { return true }
                return paragraph.markRevision != nil || paragraph.inlines.contains { $0.revision != nil }
                    || paragraph.preservedPropertiesXML?.contains("pPrChange") == true
                    || paragraph.inlines.contains { $0.format.preservedPropertiesXML?.contains("rPrChange") == true }
            case .table(let table):
                return hasLayoutChange(table) || table.rows.contains { row in
                    hasMark(row.preservedPropertiesXML, "ins", "del") || row.cells.contains {
                        hasMark($0.preservedPropertiesXML, "cellIns", "cellDel") || contains($0.blocks)
                    }
                }
            case .preserved:
                return false
            }
        }
    }

    fileprivate static func hasMark(_ xml: String?, _ insertion: String, _ deletion: String) -> Bool {
        guard let xml, xml.contains(insertion) || xml.contains(deletion), let properties = element(xml) else { return false }
        return properties.children.contains { $0.name == insertion || $0.name == deletion }
    }

    private static func keep(_ xml: inout String?, insertion: String, deletion: String, accept: Bool) -> Bool {
        guard let source = xml, hasMark(source, insertion, deletion) else { return true }
        var keep = true
        guard let edited = DOCXPatcher.editing(source, { properties in
            keep = properties.firstChild(named: accept ? deletion : insertion) == nil
            properties.children.filter { $0.name == insertion || $0.name == deletion }.forEach(properties.removeChild)
        }) else { return true }
        xml = edited
        return keep
    }

    // MARK: - Formatting changes

    private static func element(_ xml: String) -> XMLElement? {
        XMLLite.fragment(xml, namespaces: DOCXPatcher.namespaceBindings(for: xml))
    }

    private static func resolvedRunProperties(_ xml: String, accept: Bool, colors: [String: String]) -> RunFormat? {
        guard let edited = DOCXPatcher.editing(xml, { rPr in
            guard let change = rPr.firstChild(named: "rPrChange") else { return }
            if accept {
                rPr.removeChild(change)
            } else {
                let old = change.firstChild(named: "rPr")?.children ?? []
                rPr.children.forEach(rPr.removeChild)
                for (index, child) in old.enumerated() { rPr.insertChild(child, at: index) }
            }
        }) else { return nil }
        let style = element(edited).map { PropertyReader.runStyle(from: $0, colors: colors) } ?? RunStyle()
        return RunFormat(style: style, original: style, preservedPropertiesXML: edited == "<w:rPr/>" ? nil : edited)
    }

    private static func resolveFormatting(of paragraph: inout Paragraph, accept: Bool, colors: [String: String]) {
        guard let xml = paragraph.preservedPropertiesXML, xml.contains("pPrChange"),
              let edited = DOCXPatcher.editing(xml, { pPr in
                  guard let change = pPr.firstChild(named: "pPrChange") else { return }
                  pPr.removeChild(change)
                  guard !accept else { return }
                  // The properties as they were; the mark's formatting and the section stay.
                  let kept: Set<String> = ["rPr", "sectPr"]
                  pPr.children.filter { !kept.contains($0.name) }.forEach(pPr.removeChild)
                  for child in change.firstChild(named: "pPr")?.children ?? [] {
                      pPr.insertChild(child, at: pPr.children.count)
                  }
                  pPr.sortChildren(by: DOCXPatcher.paragraphPropertyOrder)
              }) else { return }
        let properties = element(edited).map { PropertyReader.paragraphProperties(from: $0, colors: colors) } ?? ParagraphProperties()
        paragraph.preservedPropertiesXML = edited
        paragraph.properties = properties
        paragraph.originalProperties = properties
    }
}

extension WordDocument {
    public var hasRevisions: Bool {
        pageSetup.preservedXML?.contains("sectPrChange") == true ||
            trailingXML.contains(where: Revisions.isMoveMarker) || Revisions.contains(body)
    }

    public mutating func resolveRevisions(accept: Bool) {
        guard protection == nil else { return }
        if !accept { Revisions.restoreNumbering(in: &body, numbering: &numbering) }
        body = Revisions.resolve(body, accept: accept, styles: styles)
        trailingXML.removeAll(where: Revisions.isMoveMarker)
        pageSetup = Revisions.section(pageSetup, accept: accept)
    }
}

extension Revisions {
    fileprivate static func isMoveMarker(_ xml: String) -> Bool {
        guard xml.contains("moveFromRange") || xml.contains("moveToRange"), let node = element(xml) else { return false }
        return ["moveFromRangeStart", "moveFromRangeEnd", "moveToRangeStart", "moveToRangeEnd"].contains(node.name)
    }

    private static func resolved(_ xml: String?, change: String, accept: Bool) -> String? {
        guard let xml, xml.contains(change) else { return xml }
        return DOCXPatcher.editing(xml) { properties in
            guard let revision = properties.firstChild(named: change) else { return }
            properties.removeChild(revision)
            guard !accept, let previous = revision.firstChild(named: properties.name) else { return }
            properties.children.forEach(properties.removeChild)
            for child in previous.children { properties.insertChild(child, at: properties.children.count) }
        } ?? xml
    }

    fileprivate static func section(_ setup: PageSetup, accept: Bool) -> PageSetup {
        guard setup.preservedXML?.contains("sectPrChange") == true,
              let xml = resolved(DOCXPatcher.sectionPropertiesXML(for: setup), change: "sectPrChange", accept: accept),
              let node = element(xml) else { return setup }
        var result = PageSetupReader.pageSetup(from: node)
        result.gutterAtTop = setup.gutterAtTop
        result.mirrorMargins = setup.mirrorMargins
        result.preservedXML = xml
        result.original = result.values
        return result
    }

    fileprivate static func resolveStructure(of paragraph: inout Paragraph, accept: Bool, sectionOnly: Bool = false) {
        if let setup = paragraph.section, setup.preservedXML?.contains("sectPrChange") == true {
            let restored = section(setup, accept: accept)
            if let xml = paragraph.preservedPropertiesXML, let sectionXML = restored.preservedXML, let node = element(sectionXML) {
                paragraph.preservedPropertiesXML = DOCXPatcher.editing(xml) { properties in
                    if let current = properties.firstChild(named: "sectPr") { properties.replaceChild(current, with: node) }
                } ?? xml
            }
            paragraph.section = restored
        }
        guard !sectionOnly, let xml = paragraph.preservedPropertiesXML, xml.contains("numberingChange") else { return }
        paragraph.preservedPropertiesXML = DOCXPatcher.editing(xml) { properties in
            guard let numbering = properties.firstChild(named: "numPr") else { return }
            numbering.children(named: "numberingChange").forEach(numbering.removeChild)
        } ?? xml
    }

    private static func hasLayoutChange(_ table: Table) -> Bool {
        table.gridChangeXML != nil || table.preservedPropertiesXML?.contains("tblPrChange") == true ||
            table.rows.contains { row in
                row.preservedPropertiesXML?.contains("trPrChange") == true ||
                    row.exceptionsXML?.contains("tblPrExChange") == true || row.cells.contains { cell in
                        guard let xml = cell.preservedPropertiesXML else { return false }
                        return xml.contains("tcPrChange") || xml.contains("cellMerge")
                    }
            }
    }

    private static func resolvedCell(_ source: String?, accept: Bool) -> String {
        guard let xml = resolved(source, change: "tcPrChange", accept: accept) else { return "" }
        guard xml.contains("cellMerge") else { return xml }
        return DOCXPatcher.editing(xml) { properties in
            guard let merge = properties.firstChild(named: "cellMerge") else { return }
            properties.removeChild(merge)
            let value = merge.attribute(accept ? "vMerge" : "vMergeOrig")
            if accept && value == nil { return }
            properties.children(named: "vMerge").forEach(properties.removeChild)
            guard let value, ["rest", "restart", "cont", "continue"].contains(value) else { return }
            let mark = XMLElement.word("vMerge", ["val": value.hasPrefix("rest") ? "restart" : "continue"])
            let index = properties.children.prefix { ["cnfStyle", "tcW", "gridSpan", "hMerge"].contains($0.name) }.count
            properties.insertChild(mark, at: index)
        } ?? xml
    }

    fileprivate static func resolveTable(_ table: inout Table, accept: Bool, styles: StyleSheet, target: String? = nil) {
        resolveLayout(of: &table, accept: accept, styles: styles, target: target)
        table.rows = table.rows.compactMap { row in
            var row = row
            if target == nil || target == row.id.uuidString {
                guard keep(&row.preservedPropertiesXML, insertion: "ins", deletion: "del", accept: accept) else { return nil }
            }
            row.cells = row.cells.compactMap { cell in
                var cell = cell
                guard target == nil || target == cell.id.uuidString else { return cell }
                return keep(&cell.preservedPropertiesXML, insertion: "cellIns", deletion: "cellDel", accept: accept) ? cell : nil
            }
            return row.cells.isEmpty ? nil : row
        }
    }

    private static func resolveLayout(of table: inout Table, accept: Bool, styles: StyleSheet, target: String?) {
        guard hasLayoutChange(table) else { return }
        func properties(_ source: String?, _ change: String, _ id: UUID) -> String {
            if let target, target != id.uuidString { return source ?? "" }
            return resolved(source, change: change, accept: accept) ?? ""
        }
        var xml = "<w:tbl>" + properties(table.preservedPropertiesXML, "tblPrChange", table.id)
        let gridSelected = target == nil || target == "grid/" + table.id.uuidString
        var grid = table.gridColumns
        if gridSelected, !accept, let change = table.gridChangeXML, let previous = element(change)?.firstChild(named: "tblGrid") {
            grid = previous.children(named: "gridCol").map { Int($0.attribute("w") ?? "") ?? 0 }
        }
        xml += "<w:tblGrid>" + grid.map { "<w:gridCol w:w=\"\($0)\"/>" }.joined()
        if !gridSelected { xml += table.gridChangeXML ?? "" }
        xml += "</w:tblGrid>"
        for row in table.rows {
            xml += "<w:tr>" + properties(row.exceptionsXML, "tblPrExChange", row.id)
            xml += properties(row.preservedPropertiesXML, "trPrChange", row.id)
            for cell in row.cells {
                let selected = target == nil || target == cell.id.uuidString
                let value = selected ? resolvedCell(cell.preservedPropertiesXML, accept: accept) : cell.preservedPropertiesXML ?? ""
                xml += "<w:tc>" + value + "</w:tc>"
            }
            xml += "</w:tr>"
        }
        guard var layout = DOCXReader.tableLayout(xml + "</w:tbl>", styles: styles), layout.rows.count == table.rows.count else { return }
        layout.id = table.id
        layout.leadingXML = table.leadingXML
        layout.originalXML = nil
        layout.originalRows = nil
        for row in table.rows.indices {
            guard layout.rows[row].cells.count == table.rows[row].cells.count else { return }
            layout.rows[row].id = table.rows[row].id
            for cell in table.rows[row].cells.indices {
                layout.rows[row].cells[cell].id = table.rows[row].cells[cell].id
                layout.rows[row].cells[cell].blocks = table.rows[row].cells[cell].blocks
            }
        }
        table = layout
    }
}

extension Revisions {
    fileprivate static func resolveFieldNumbers(_ inlines: inout [Inline], accept: Bool) {
        guard inlines.contains(where: {
            if case .runChild(let xml, _) = $0.content { return xml.contains("numberingChange") }
            return false
        }) else { return }
        for field in Fields.fields(in: inlines).reversed() {
            guard let separator = field.separator else { continue }
            for index in [field.begin, separator, field.end] {
                guard case .runChild(let xml, let display) = inlines[index].content,
                      let change = element(xml)?.firstChild(named: "numberingChange"),
                      let edited = DOCXPatcher.editing(xml, { node in
                          node.children(named: "numberingChange").forEach(node.removeChild)
                      }) else { continue }
                inlines[index].content = .runChild(xml: edited, display: display)
                if !accept, let previous = change.attribute("original") {
                    let format = inlines[separator + 1].format
                    inlines.replaceSubrange((separator + 1)..<field.end, with: [Inline(.text(previous), format: format)])
                }
                break
            }
        }
    }

    fileprivate static func restoreNumbering(in blocks: inout [Block], numbering: inout NumberingDefinitions) {
        for index in blocks.indices {
            switch blocks[index] {
            case .paragraph(var paragraph):
                guard let xml = paragraph.preservedPropertiesXML, xml.contains("numberingChange"),
                      let properties = element(xml), properties.firstChild(named: "pPrChange") == nil,
                      let change = properties.firstChild(named: "numPr")?.firstChild(named: "numberingChange") else { continue }
                let original = change.attribute("original") ?? ""
                if let list = previousList(original, numbering: &numbering) {
                    paragraph.properties.list = list
                } else if original.isEmpty {
                    paragraph.properties.list = ListReference(numberingID: 0, level: 0)
                }
                paragraph.originalXML = nil
                blocks[index] = .paragraph(paragraph)
            case .table(var table):
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        restoreNumbering(in: &table.rows[row].cells[cell].blocks, numbering: &numbering)
                    }
                }
                blocks[index] = .table(table)
            case .preserved: break
            }
        }
    }

    private static func previousList(_ original: String, numbering: inout NumberingDefinitions) -> ListReference? {
        let formats = ["decimal", "upperRoman", "lowerRoman", "upperLetter", "lowerLetter", "ordinal", "cardinalText", "ordinalText", "hex"]
        var levels: [Int: NumberingDefinitions.ListLevel] = [:]
        var text = ""
        var last: Int?
        var cursor = original.startIndex
        for match in original.matches(of: #/%%|%([1-9]):([0-9]+):([0-9]+):/#) {
            text += original[cursor..<match.range.lowerBound]
            cursor = match.range.upperBound
            if match.output.0 == "%%" { text += "%"; continue }
            guard let key = match.output.1.flatMap({ Int($0) }), let start = match.output.2.flatMap({ Int32($0) }),
                  let format = match.output.3.flatMap({ Int($0) }), formats.indices.contains(format) else { return nil }
            if let last { levels[last]?.text = text }
            text += "%\(key)"
            last = key - 1
            levels[key - 1] = .init(format: formats[format], text: text, start: Int(start))
        }
        guard let last else { return nil }
        text += original[cursor...]
        levels[last]?.text = text
        return ListReference(numberingID: numbering.addList(levels: levels, kind: .numbered), level: last)
    }
}

private struct MoveRange {
    let indices: ClosedRange<Int>
    let kind: Revision.Kind
}

extension Revisions {
    fileprivate static func moves(in paragraphs: [Paragraph], trailing: [String]) -> [(String, [MoveRange])] {
        var ranges: [String: [MoveRange]] = [:]
        var names: [String] = []
        var starts: [String: (String, Int)] = [:]
        var lastRun: [Revision.Kind: Int] = [:]
        // Each leading element, inline and paragraph mark occupies one position in reading order.
        var position = 0
        func visit(_ xml: String) {
            guard xml.contains("Range"), xml.contains("move"), let marker = element(xml),
                  let id = marker.attribute("id") else { return }
            let kind: Revision.Kind
            switch marker.name {
            case "moveFromRangeStart", "moveFromRangeEnd": kind = .moveFrom
            case "moveToRangeStart", "moveToRangeEnd": kind = .moveTo
            default: return
            }
            let key = kind.rawValue + "/" + id
            if marker.name.hasSuffix("Start") {
                if let name = marker.attribute("name"), !name.isEmpty { starts[key] = (name, position) }
            } else if let (name, start) = starts.removeValue(forKey: key), let last = lastRun[kind], last > start {
                if ranges[name] == nil { names.append(name) }
                ranges[name, default: []].append(MoveRange(indices: start...position, kind: kind))
            }
        }
        for paragraph in paragraphs {
            for xml in paragraph.leadingXML { visit(xml); position += 1 }
            for inline in paragraph.inlines {
                if case .paragraphChild(let xml, _) = inline.content { visit(xml) }
                if let kind = inline.revision?.kind { lastRun[kind] = position }
                position += 1
            }
            if let kind = paragraph.markRevision?.kind { lastRun[kind] = position }
            position += 1
        }
        for xml in trailing { visit(xml); position += 1 }
        return names.compactMap { name in
            guard let pair = ranges[name], pair.count == 2, pair[0].kind != pair[1].kind,
                  !pair[0].indices.overlaps(pair[1].indices) else { return nil }
            return ("move/" + name, pair)
        }
    }

    fileprivate static func resolveMove(_ pair: [MoveRange], in body: inout [Block], trailing: inout [String], accept: Bool) {
        var position = 0
        func boundary() -> Bool {
            pair.contains { $0.indices.lowerBound == position || $0.indices.upperBound == position }
        }
        func keepXML(_ xml: String) -> Bool {
            defer { position += 1 }
            return !boundary()
        }
        func resolve(_ blocks: inout [Block]) {
            var result: [Block] = []
            var join = false
            for block in blocks {
                let joining = join
                join = false
                switch block {
                case .paragraph(var paragraph):
                    let end = position + paragraph.leadingXML.count + paragraph.inlines.count
                    guard joining || pair.contains(where: { $0.indices.overlaps(position...end) }) else {
                        position = end + 1
                        result.append(block)
                        continue
                    }
                    paragraph.leadingXML = paragraph.leadingXML.filter(keepXML)
                    paragraph.inlines = paragraph.inlines.compactMap { inline in
                        defer { position += 1 }
                        if boundary() { return nil }
                        guard let kind = inline.revision?.kind,
                              pair.contains(where: { $0.kind == kind && $0.indices.contains(position) }) else { return inline }
                        guard kind.adds == accept else { return nil }
                        var retained = inline
                        retained.revision = nil
                        return retained
                    }
                    if let kind = paragraph.markRevision?.kind,
                       pair.contains(where: { $0.kind == kind && $0.indices.contains(position) }) {
                        paragraph.markRevision = nil
                        join = kind.adds != accept
                    }
                    position += 1
                    if joining, case .paragraph(let previous) = result.last {
                        result.removeLast()
                        paragraph.leadingXML = previous.leadingXML + paragraph.leadingXML
                        paragraph.inlines = previous.inlines + paragraph.inlines
                    }
                    paragraph.originalXML = nil
                    result.append(.paragraph(paragraph))
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            resolve(&table.rows[row].cells[cell].blocks)
                        }
                    }
                    result.append(.table(table))
                case .preserved: result.append(block)
                }
            }
            blocks = result
        }
        resolve(&body)
        trailing = trailing.filter(keepXML)
    }
}

public struct StructuralChange: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    fileprivate let container: UUID?
}

extension WordDocument {
    public var structuralChanges: [StructuralChange] {
        var changes: [StructuralChange] = []
        var section = 1, tableNumber = 0, paragraphNumber = 0
        let sectionTitle = String(localized: "Structure.Section", bundle: .engine)
        func scan(_ blocks: [Block]) {
            for block in blocks {
                switch block {
                case .paragraph(let paragraph):
                    paragraphNumber += 1
                    if let setup = paragraph.section {
                        if setup.preservedXML?.contains("sectPrChange") == true {
                            changes.append(.init(id: paragraph.id.uuidString, label: "\(sectionTitle) \(section)", container: paragraph.id))
                        }
                        section += 1
                    }
                    if paragraph.preservedPropertiesXML?.contains("numberingChange") == true || paragraph.inlines.contains(where: {
                        if case .runChild(let xml, _) = $0.content { return xml.contains("numberingChange") }
                        return false
                    }) {
                        let title = String(localized: "Structure.Number", bundle: .engine)
                        changes.append(.init(id: "number/" + paragraph.id.uuidString, label: "\(title) ¶\(paragraphNumber)", container: paragraph.id))
                    }
                case .table(let table):
                    tableNumber += 1
                    let title = String(localized: "Structure.Table", bundle: .engine) + " \(tableNumber)"
                    if table.preservedPropertiesXML?.contains("tblPrChange") == true {
                        changes.append(.init(id: table.id.uuidString, label: title, container: table.id))
                    }
                    if table.gridChangeXML != nil {
                        changes.append(.init(id: "grid/" + table.id.uuidString,
                                             label: title + " · " + String(localized: "Structure.Grid", bundle: .engine), container: table.id))
                    }
                    for (r, row) in table.rows.enumerated() {
                        let rowTitle = title + " · " + String(localized: "Structure.Row", bundle: .engine) + " \(r + 1)"
                        if row.preservedPropertiesXML?.contains("trPrChange") == true ||
                            row.exceptionsXML?.contains("tblPrExChange") == true || Revisions.hasMark(row.preservedPropertiesXML, "ins", "del") {
                            changes.append(.init(id: row.id.uuidString, label: rowTitle, container: table.id))
                        }
                        for (c, cell) in row.cells.enumerated() {
                            if let xml = cell.preservedPropertiesXML,
                               ["tcPrChange", "cellMerge", "cellIns", "cellDel"].contains(where: { xml.contains($0) }) {
                                let label = rowTitle + " · " + String(localized: "Structure.Cell", bundle: .engine) + " \(c + 1)"
                                changes.append(.init(id: cell.id.uuidString, label: label, container: table.id))
                            }
                            scan(cell.blocks)
                        }
                    }
                case .preserved: break
                }
            }
        }
        scan(body)
        if pageSetup.preservedXML?.contains("sectPrChange") == true {
            changes.append(.init(id: "finalSection", label: "\(sectionTitle) \(section)", container: nil))
        }
        for (offset, move) in Revisions.moves(in: allParagraphs, trailing: trailingXML).enumerated() {
            let title = String(localized: "Structure.Move", bundle: .engine)
            changes.append(.init(id: move.0, label: "\(title) \(offset + 1)", container: nil))
        }
        return changes
    }

    @discardableResult
    public mutating func resolveStructure(_ id: String, accept: Bool) -> Bool {
        guard protection == nil else { return false }
        if id.hasPrefix("move/") {
            guard let pair = Revisions.moves(in: allParagraphs, trailing: trailingXML).first(where: { $0.0 == id }) else { return false }
            Revisions.resolveMove(pair.1, in: &body, trailing: &trailingXML, accept: accept)
            return true
        }
        guard let target = structuralChanges.first(where: { $0.id == id }) else { return false }
        guard let container = target.container else {
            pageSetup = Revisions.section(pageSetup, accept: accept)
            return true
        }
        let styles = styles
        func resolve(_ blocks: inout [Block], numbering: inout NumberingDefinitions) -> Bool {
            for index in blocks.indices {
                switch blocks[index] {
                case .paragraph(var paragraph) where paragraph.id == container:
                    if id.hasPrefix("number/") {
                        if !accept {
                            var single: [Block] = [.paragraph(paragraph)]
                            Revisions.restoreNumbering(in: &single, numbering: &numbering)
                            if case .paragraph(let restored) = single[0] { paragraph = restored }
                        }
                        Revisions.resolveFieldNumbers(&paragraph.inlines, accept: accept)
                        let section = paragraph.section
                        paragraph.section = nil
                        Revisions.resolveStructure(of: &paragraph, accept: accept)
                        paragraph.section = section
                    } else {
                        Revisions.resolveStructure(of: &paragraph, accept: accept, sectionOnly: true)
                    }
                    paragraph.originalXML = nil
                    blocks[index] = .paragraph(paragraph)
                    return true
                case .table(var table):
                    if table.id == container {
                        Revisions.resolveTable(&table, accept: accept, styles: styles, target: id)
                        if table.rows.isEmpty { blocks.remove(at: index) } else { blocks[index] = .table(table) }
                        if blocks.isEmpty { blocks.append(.paragraph(Paragraph())) }
                        return true
                    }
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            if resolve(&table.rows[row].cells[cell].blocks, numbering: &numbering) {
                                blocks[index] = .table(table)
                                return true
                            }
                        }
                    }
                default: break
                }
            }
            return false
        }
        return resolve(&body, numbering: &numbering)
    }
}
