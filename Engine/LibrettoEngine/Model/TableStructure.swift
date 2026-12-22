import Foundation

/// A cell picked out by its row and the grid column it starts at.
public struct CellPosition: Hashable, Sendable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

/// Changes to a table's structure: rows and columns anywhere, merged and
/// split cells, widths, shading, borders, its style and its header rows.
///
/// The model and the kept properties change together: what the properties
/// say of a cell's span and merge, its shading, or the table's style and
/// borders is patched in place, so everything else they say survives.
extension TableEditing {
    // MARK: - The grid

    /// The grid column each cell of a row starts at.
    public static func gridStarts(of row: TableRow) -> [Int] {
        var column = 0
        return row.cells.map { cell in
            defer { column += max(1, cell.gridSpan) }
            return column
        }
    }

    /// The cell of a row that covers a grid column.
    public static func cellIndex(in row: TableRow, coveringColumn column: Int) -> Int? {
        let starts = gridStarts(of: row)
        return row.cells.indices.first { column >= starts[$0] && column < starts[$0] + max(1, row.cells[$0].gridSpan) }
    }

    private static func emptyCell() -> TableCell {
        TableCell(blocks: [.paragraph(Paragraph())])
    }

    // MARK: - Rows

    /// A new row before or after `index`, its cells spanning as that row's do.
    public static func insertRow(in table: inout Table, at index: Int, below: Bool) {
        guard table.rows.indices.contains(index) else { return addRow(to: &table) }
        let model = table.rows[index]
        var row = TableRow(cells: model.cells.map { cell in
            var fresh = emptyCell()
            fresh.gridSpan = cell.gridSpan
            fresh.preservedPropertiesXML = cell.preservedPropertiesXML.flatMap { patchCell($0) { tcPr in
                // The new row's cells carry on no vertical merge, and none of the text's shading.
                tcPr.children(named: "vMerge").forEach(tcPr.removeChild)
            } }
            fresh.shadingHex = cell.shadingHex
            fresh.shadingPattern = cell.shadingPattern
            return fresh
        })
        row.preservedPropertiesXML = model.preservedPropertiesXML.flatMap { trPr in
            DOCXPatcher.editing(trPr) { $0.children(named: "tblHeader").forEach($0.removeChild) }
        }
        let target = below ? index + 1 : index
        if target > 0, target < table.rows.count {
            let next = table.rows[target]
            let starts = gridStarts(of: next)
            for (i, start) in gridStarts(of: row).enumerated() {
                if let j = starts.firstIndex(of: start), next.cells[j].verticalMerge == .continue,
                   row.cells[i].gridSpan == next.cells[j].gridSpan {
                    setVerticalMerge(&row.cells[i], .continue)
                }
            }
        }
        let extendsHeader = target < table.rows.count && table.rows[target].isHeader && table.rows.prefix(target).allSatisfy(\.isHeader)
        table.rows.insert(row, at: target)
        if extendsHeader { setHeader(in: &table, row: target, true) }
    }

    /// Deletes a row; a vertical merge it started carries on from the row after.
    public static func deleteRow(in table: inout Table, at index: Int) {
        guard table.rows.count > 1, table.rows.indices.contains(index) else { return }
        if index + 1 < table.rows.count {
            let starts = gridStarts(of: table.rows[index])
            for (cellIndex, cell) in table.rows[index].cells.enumerated() where cell.verticalMerge == .restart {
                guard let below = self.cellIndex(in: table.rows[index + 1], coveringColumn: starts[cellIndex]),
                      table.rows[index + 1].cells[below].verticalMerge == .continue else { continue }
                // The merged text moves down with the merge.
                table.rows[index + 1].cells[below].blocks = cell.blocks
                setVerticalMerge(&table.rows[index + 1].cells[below], .restart)
            }
        }
        table.rows.remove(at: index)
    }

    // MARK: - Columns

    /// A new grid column before or after `column`, taking a share of the table's width.
    public static func insertColumn(in table: inout Table, at column: Int, after: Bool) {
        let count = max(1, table.columnCount)
        let target = min(max(0, after ? column + 1 : column), count)
        if table.gridColumns.count < count {
            table.gridColumns = Array(repeating: 1440, count: count)
        }
        let total = table.gridColumns.reduce(0, +)
        let share = total / (count + 1)
        table.gridColumns = table.gridColumns.map { $0 * count / (count + 1) }
        table.gridColumns.insert(share, at: target)
        for index in table.rows.indices {
            let row = table.rows[index]
            let starts = gridStarts(of: row)
            if let inside = row.cells.indices.first(where: { starts[$0] < target && target < starts[$0] + max(1, row.cells[$0].gridSpan) }) {
                // Inside a spanning cell: the cell spans the new column too.
                setSpan(&table.rows[index].cells[inside], row.cells[inside].gridSpan + 1)
            } else {
                let position = row.cells.indices.first { starts[$0] >= target } ?? row.cells.count
                table.rows[index].cells.insert(emptyCell(), at: position)
            }
        }
        clearWidths(&table)
    }

    /// Deletes a grid column; cells spanning it span one fewer.
    public static func deleteColumn(in table: inout Table, at column: Int) {
        guard table.columnCount > 1 else { return }
        for index in table.rows.indices {
            guard let cell = cellIndex(in: table.rows[index], coveringColumn: column) else { continue }
            if table.rows[index].cells[cell].gridSpan > 1 {
                setSpan(&table.rows[index].cells[cell], table.rows[index].cells[cell].gridSpan - 1)
            } else {
                table.rows[index].cells.remove(at: cell)
            }
        }
        if table.gridColumns.indices.contains(column) {
            let removed = table.gridColumns.remove(at: column)
            // The table keeps its width: the column beside takes the room.
            if !table.gridColumns.isEmpty {
                table.gridColumns[min(column, table.gridColumns.count - 1)] += removed
            }
        }
        table.rows.removeAll { $0.cells.isEmpty }
        clearWidths(&table)
    }

    /// Sets a grid column's width, in twips.
    public static func setColumnWidth(in table: inout Table, column: Int, to width: Int) {
        if table.gridColumns.count < table.columnCount {
            table.gridColumns = Array(repeating: 1440, count: table.columnCount)
        }
        guard table.gridColumns.indices.contains(column) else { return }
        table.gridColumns[column] = max(144, width)
        table.preferredWidth = nil
        table.preferredFraction = nil
        table.autoFit = false
        clearWidths(&table)
        table.preservedPropertiesXML = patchTable(table.preservedPropertiesXML) { tblPr in
            // A fixed width for the whole table would fight the columns'.
            tblPr.children(named: "tblLayout").forEach(tblPr.removeChild)
            tblPr.insertChild(.word("tblLayout", ["type": "fixed"]), at: tblPr.children.count)
            tblPr.children(named: "tblW").forEach(tblPr.removeChild)
            tblPr.insertChild(.word("tblW", ["w": "0", "type": "auto"]), at: tblPr.children.count)
        }
    }

    // MARK: - Merging

    /// Merges a rectangle of cells, rows `rows` and grid columns `columns`,
    /// into one: their text gathered into the first.
    public static func merge(in table: inout Table, rows: ClosedRange<Int>, columns: ClosedRange<Int>) {
        guard rows.lowerBound >= 0, rows.upperBound < table.rows.count else { return }
        var gathered: [Block] = []
        for index in rows {
            let row = table.rows[index]
            let starts = gridStarts(of: row)
            let covered = row.cells.indices.filter {
                starts[$0] + max(1, row.cells[$0].gridSpan) > columns.lowerBound && starts[$0] <= columns.upperBound
            }
            guard let first = covered.first else { continue }
            let span = covered.reduce(0) { $0 + max(1, row.cells[$1].gridSpan) }
            for cell in covered {
                let blocks = row.cells[cell].blocks
                let hasText = blocks.contains { !$0.paragraphs.allSatisfy { $0.plainText.isEmpty } }
                if hasText { gathered += blocks }
            }
            var merged = table.rows[index].cells[first]
            setSpan(&merged, span)
            if rows.count > 1 { setVerticalMerge(&merged, index == rows.lowerBound ? .restart : .continue) }
            merged.blocks = [.paragraph(Paragraph())]
            table.rows[index].cells.replaceSubrange(covered.first!...covered.last!, with: [merged])
        }
        let firstRow = table.rows[rows.lowerBound]
        if let first = cellIndex(in: firstRow, coveringColumn: columns.lowerBound) {
            table.rows[rows.lowerBound].cells[first].blocks = gathered.isEmpty ? [.paragraph(Paragraph())] : gathered
            if case .paragraph = table.rows[rows.lowerBound].cells[first].blocks.last {} else {
                table.rows[rows.lowerBound].cells[first].blocks.append(.paragraph(Paragraph()))
            }
        }
        clearWidths(&table)
    }

    /// Splits a merged cell back into the cells it covers.
    public static func split(in table: inout Table, at position: CellPosition) {
        guard table.rows.indices.contains(position.row),
              let index = cellIndex(in: table.rows[position.row], coveringColumn: position.column) else { return }
        let cell = table.rows[position.row].cells[index]
        let span = max(1, cell.gridSpan)
        let start = gridStarts(of: table.rows[position.row])[index]
        // The rows below that carry on its vertical merge become cells of their own.
        if cell.verticalMerge == .restart {
            var below = position.row + 1
            while below < table.rows.count,
                  let continued = cellIndex(in: table.rows[below], coveringColumn: start),
                  table.rows[below].cells[continued].verticalMerge == .continue {
                setVerticalMerge(&table.rows[below].cells[continued], nil)
                splitSpan(in: &table.rows[below], at: continued)
                below += 1
            }
        }
        setVerticalMerge(&table.rows[position.row].cells[index], nil)
        if span > 1 { splitSpan(in: &table.rows[position.row], at: index) }
        clearWidths(&table)
    }

    private static func splitSpan(in row: inout TableRow, at index: Int) {
        let span = max(1, row.cells[index].gridSpan)
        guard span > 1 else { return }
        setSpan(&row.cells[index], 1)
        row.cells.insert(contentsOf: (1..<span).map { _ in emptyCell() }, at: index + 1)
    }

    /// Whether a rectangle of cells can be merged: it covers whole cells only.
    public static func canMerge(_ table: Table, rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> Bool {
        guard rows.lowerBound >= 0, columns.lowerBound >= 0, rows.upperBound < table.rows.count,
              columns.upperBound < table.columnCount, rows.count > 1 || columns.count > 1 else { return false }
        for index in rows {
            let row = table.rows[index]
            let starts = gridStarts(of: row)
            for (cell, start) in starts.enumerated() {
                let end = start + max(1, row.cells[cell].gridSpan) - 1
                let overlaps = end >= columns.lowerBound && start <= columns.upperBound
                if overlaps && (start < columns.lowerBound || end > columns.upperBound) { return false }
                if overlaps && index == rows.lowerBound && row.cells[cell].verticalMerge == .continue { return false }
                if overlaps && index == rows.upperBound && index + 1 < table.rows.count,
                   let below = cellIndex(in: table.rows[index + 1], coveringColumn: start),
                   table.rows[index + 1].cells[below].verticalMerge == .continue { return false }
            }
        }
        return true
    }

    // MARK: - Appearance

    public enum CellFormat: String, CaseIterable, Sendable {
        case alignTop, alignCenter, alignBottom
        case borderSingle, borderDouble, borderDotted, borderDashed, borderNone
        case margin0, margin3, margin6, margin12
        case wrap, noWrap, fitText
        case rowAuto, rowMinimum, row24, row36, rowKeep, rowSplit
        case tableLeft, tableCenter, tableRight
        case mergeCells, splitCell

        public static var title: String { String(localized: "Cells.Title", bundle: .engine) }
        public static var startLabel: String { String(localized: "Cells.Start", bundle: .engine) }
        public static var endLabel: String { String(localized: "Cells.End", bundle: .engine) }

        public var label: String {
            switch self {
            case .mergeCells: return String(localized: "Cells.mergeCells", bundle: .engine)
            case .splitCell: return String(localized: "Cells.splitCell", bundle: .engine)
            case .alignTop: return String(localized: "Cells.alignTop", bundle: .engine)
            case .alignCenter: return String(localized: "Cells.alignCenter", bundle: .engine)
            case .alignBottom: return String(localized: "Cells.alignBottom", bundle: .engine)
            case .borderSingle: return String(localized: "Cells.borderSingle", bundle: .engine)
            case .borderDouble: return String(localized: "Cells.borderDouble", bundle: .engine)
            case .borderDotted: return String(localized: "Cells.borderDotted", bundle: .engine)
            case .borderDashed: return String(localized: "Cells.borderDashed", bundle: .engine)
            case .borderNone: return String(localized: "Cells.borderNone", bundle: .engine)
            case .wrap: return String(localized: "Cells.wrap", bundle: .engine)
            case .noWrap: return String(localized: "Cells.noWrap", bundle: .engine)
            case .tableLeft: return String(localized: "Cells.tableLeft", bundle: .engine)
            case .tableCenter: return String(localized: "Cells.tableCenter", bundle: .engine)
            case .tableRight: return String(localized: "Cells.tableRight", bundle: .engine)
            case .rowKeep: return String(localized: "Cells.rowKeep", bundle: .engine)
            case .rowSplit: return String(localized: "Cells.rowSplit", bundle: .engine)
            case .rowAuto: return String(localized: "Cells.rowAuto", bundle: .engine)
            case .rowMinimum: return String(localized: "Cells.rowMinimum", bundle: .engine)
            case .row24: return String(localized: "Cells.row24", bundle: .engine)
            case .row36: return String(localized: "Cells.row36", bundle: .engine)
            case .fitText: return String(localized: "Cells.fitText", bundle: .engine)
            case .margin0: return String(localized: "Cells.margin0", bundle: .engine)
            case .margin3: return String(localized: "Cells.margin3", bundle: .engine)
            case .margin6: return String(localized: "Cells.margin6", bundle: .engine)
            case .margin12: return String(localized: "Cells.margin12", bundle: .engine)
            }
        }
    }

    public static func format(_ format: CellFormat, in table: inout Table, from start: CellPosition, to end: CellPosition) {
        let columns = min(start.column, end.column)...max(start.column, end.column)
        let rows = min(start.row, end.row)...max(start.row, end.row)
        switch format {
        case .mergeCells:
            if canMerge(table, rows: rows, columns: columns) { merge(in: &table, rows: rows, columns: columns) }
            return
        case .splitCell:
            var origin = start
            while origin.row > 0, table.rows.indices.contains(origin.row),
                  let i = cellIndex(in: table.rows[origin.row], coveringColumn: origin.column),
                  table.rows[origin.row].cells[i].verticalMerge == .continue { origin.row -= 1 }
            split(in: &table, at: origin)
            return
        case .tableLeft, .tableCenter, .tableRight:
            let alignment: ParagraphAlignment = format == .tableLeft ? .leading : format == .tableCenter ? .center : .trailing
            let logical: ParagraphAlignment = alignment == .center ? .center
                : (alignment == .trailing) != table.rightToLeft ? .trailing : .leading
            if table.position != nil {
                table.positionedAlignment = alignment
                table.position?.x = 0
                table.position?.xSpec = alignment.rawValue
            }
            table.alignment = logical == .leading ? nil : logical
            table.indent = nil
            table.preservedPropertiesXML = patchTable(table.preservedPropertiesXML) { properties in
                properties.children(named: "jc").forEach(properties.removeChild)
                properties.children(named: "tblInd").forEach(properties.removeChild)
                properties.insertChild(.word("jc", ["val": logical.rawValue]), at: properties.children.count)
                if let position = properties.firstChild(named: "tblpPr") {
                    position.setWordAttribute("tblpX", nil)
                    position.setWordAttribute("tblpXSpec", alignment.rawValue)
                }
            }
            return
        case .rowKeep, .rowSplit:
            let keep = format == .rowKeep
            for index in table.rows.indices where rows.contains(index) {
                let source = table.rows[index].preservedPropertiesXML ?? "<w:trPr/>"
                guard let xml = DOCXPatcher.editing(source, { properties in
                    properties.children(named: "cantSplit").forEach(properties.removeChild)
                    properties.insertChild(.word("cantSplit", ["val": keep ? "1" : "0"]), at: properties.children.count)
                    properties.sortChildren(by: rowPropertyOrder)
                }) else { continue }
                table.rows[index].cannotSplit = keep
                table.rows[index].preservedPropertiesXML = xml
            }
            return
        case .rowAuto, .rowMinimum, .row24, .row36:
            for index in table.rows.indices where rows.contains(index) {
                var row = table.rows[index]
                row.height = format == .rowAuto ? nil : format == .row36 ? 720 : 480
                row.isHeightExact = format == .row24 || format == .row36
                guard let xml = DOCXPatcher.editing(row.preservedPropertiesXML ?? "<w:trPr/>", { properties in
                    properties.children(named: "trHeight").forEach(properties.removeChild)
                    if let height = row.height {
                        let attributes = ["val": String(height), "hRule": row.isHeightExact ? "exact" : "atLeast"]
                        properties.insertChild(.word("trHeight", attributes), at: properties.children.count)
                    }
                    properties.sortChildren(by: rowPropertyOrder)
                }) else { continue }
                row.preservedPropertiesXML = xml == "<w:trPr/>" ? nil : xml
                table.rows[index] = row
            }
            return
        default: break
        }
        for row in table.rows.indices where rows.contains(row) {
            let starts = gridStarts(of: table.rows[row])
            for i in starts.indices {
                let cell = table.rows[row].cells[i]
                guard columns.overlaps(starts[i]..<(starts[i] + max(1, cell.gridSpan))) else { continue }
                apply(format, to: &table.rows[row].cells[i])
                guard cell.verticalMerge != nil else { continue }
                for step in [-1, 1] where !rows.contains(row + step) {
                    var next = row + step
                    var merge = cell.verticalMerge
                    while table.rows.indices.contains(next),
                          let j = cellIndex(in: table.rows[next], coveringColumn: starts[i]),
                          let other = table.rows[next].cells[j].verticalMerge,
                          table.rows[next].cells[j].gridSpan == cell.gridSpan,
                          step < 0 ? merge == .continue : other == .continue {
                        apply(format, to: &table.rows[next].cells[j])
                        merge = other
                        next += step
                    }
                }
            }
        }
    }

    private static func apply(_ format: CellFormat, to cell: inout TableCell) {
        var updated = cell
        let xml = patchCell(cell.preservedPropertiesXML ?? "<w:tcPr/>") { properties in
            func replace(_ name: String, _ child: XMLElement) {
                properties.children(named: name).forEach(properties.removeChild)
                properties.insertChild(child, at: properties.children.count)
            }
            switch format {
            case .mergeCells, .splitCell, .tableLeft, .tableCenter, .tableRight, .rowAuto, .rowMinimum, .row24, .row36, .rowKeep, .rowSplit: return
            case .alignTop, .alignCenter, .alignBottom:
                let alignment: TableCell.VerticalAlignment = format == .alignTop ? .top : format == .alignCenter ? .center : .bottom
                replace("vAlign", .word("vAlign", ["val": alignment.rawValue]))
                updated.verticalAlignment = alignment
            case .margin0, .margin3, .margin6, .margin12:
                let points = format == .margin0 ? 0 : format == .margin3 ? 3 : format == .margin6 ? 6 : 12
                let margins = XMLElement.word("tcMar")
                for side in ["top", "left", "bottom", "right"] {
                    margins.insertChild(.word(side, ["w": String(points * 20), "type": "dxa"]), at: margins.children.count)
                }
                replace("tcMar", margins)
                updated.margins = PropertyReader.cellMargins(margins)
            case .borderSingle, .borderDouble, .borderDotted, .borderDashed, .borderNone:
                let borders = properties.firstChild(named: "tcBorders") ?? .word("tcBorders")
                let styles: [CellFormat: String] = [.borderSingle: "single", .borderDouble: "double", .borderDotted: "dotted", .borderDashed: "dashed"]
                for side in ["start", "end", "top", "left", "bottom", "right"] { borders.children(named: side).forEach(borders.removeChild) }
                for (index, side) in ["top", "left", "bottom", "right"].enumerated() {
                    let attributes = styles[format].map { ["val": $0, "sz": format == .borderDouble ? "18" : "8", "color": "auto"] } ?? ["val": "nil"]
                    borders.insertChild(.word(side, attributes), at: index)
                }
                replace("tcBorders", borders)
                updated.borders = PropertyReader.tableBorders(borders)
            case .wrap, .fitText, .noWrap:
                updated.noWrap = format == .noWrap
                updated.fitText = format == .fitText
                replace("noWrap", .word("noWrap", ["val": updated.noWrap ? "1" : "0"]))
                replace("tcFitText", .word("tcFitText", ["val": updated.fitText ? "1" : "0"]))
            }
        }
        guard let xml else { return }
        updated.preservedPropertiesXML = xml
        cell = updated
    }

    public static func setShading(in table: inout Table, cells: [CellPosition], hex: String?) {
        for position in cells {
            guard table.rows.indices.contains(position.row),
                  let index = cellIndex(in: table.rows[position.row], coveringColumn: position.column) else { continue }
            var cell = table.rows[position.row].cells[index]
            cell.shadingHex = hex
            cell.shadingPattern = nil
            cell.preservedPropertiesXML = patchCell(cell.preservedPropertiesXML ?? "<w:tcPr/>") { tcPr in
                tcPr.children(named: "shd").forEach(tcPr.removeChild)
                if let hex { tcPr.insertChild(.word("shd", ["val": "clear", "color": "auto", "fill": hex]), at: tcPr.children.count) }
            }
            table.rows[position.row].cells[index] = cell
        }
    }

    public enum BorderPreset: String, CaseIterable, Identifiable, Sendable {
        case all, outside, inside, none
        public var id: String { rawValue }
    }

    /// The table's own borders: every line, the outside, the inside, or none.
    public static func setBorders(in table: inout Table, _ preset: BorderPreset, colorHex: String? = nil) {
        let line = ["val": "single", "sz": "4", "space": "0", "color": colorHex ?? "auto"]
        let none = ["val": "nil"]
        let outside = preset == .all || preset == .outside
        let inside = preset == .all || preset == .inside
        table.preservedPropertiesXML = patchTable(table.preservedPropertiesXML) { tblPr in
            tblPr.children(named: "tblBorders").forEach(tblPr.removeChild)
            let borders = XMLElement.word("tblBorders")
            for side in ["top", "left", "bottom", "right"] { borders.insertChild(.word(side, outside ? line : none), at: borders.children.count) }
            for side in ["insideH", "insideV"] { borders.insertChild(.word(side, inside ? line : none), at: borders.children.count) }
            tblPr.insertChild(borders, at: tblPr.children.count)
        }
        table.hasBorders = preset != .none
        table.borderColorHex = colorHex
        let drawn: BorderLine? = BorderLine(style: "single", size: 4, colorHex: colorHex, space: 0)
        table.borders = TableBorders(sides: [
            .top: outside ? drawn : nil, .left: outside ? drawn : nil, .bottom: outside ? drawn : nil,
            .right: outside ? drawn : nil, .insideH: inside ? drawn : nil, .insideV: inside ? drawn : nil,
        ])
    }

    /// Puts the table in a table style, or none.
    public static func setStyle(in table: inout Table, styleID: String?, styles: StyleSheet) {
        table.styleID = styleID
        table.styleRightToLeft = styles.tableRightToLeft(styleID: styleID)
        table.preservedPropertiesXML = patchTable(table.preservedPropertiesXML) { tblPr in
            tblPr.children(named: "tblStyle").forEach(tblPr.removeChild)
            if let styleID { tblPr.insertChild(.word("tblStyle", ["val": styleID]), at: 0) }
            // The style's borders show once the table's own give way to them.
            tblPr.children(named: "tblBorders").forEach(tblPr.removeChild)
        }
        table.hasBorders = styles.tableHasBorders(styleID: styleID)
        table.borderColorHex = styles.tableBorderColor(styleID: styleID)
        table.borders = nil
    }

    /// Which of its style's parts the table shows: header row, banding, first column and so on.
    public static func setLook(in table: inout Table, _ look: TableLook) {
        table.look = look
        table.preservedPropertiesXML = patchTable(table.preservedPropertiesXML) { tblPr in
            tblPr.children(named: "tblLook").forEach(tblPr.removeChild)
            func flag(_ on: Bool) -> String { on ? "1" : "0" }
            var value = 0
            if look.firstRow { value |= 0x0020 }
            if look.lastRow { value |= 0x0040 }
            if look.firstColumn { value |= 0x0080 }
            if look.lastColumn { value |= 0x0100 }
            if !look.bandedRows { value |= 0x0200 }
            if !look.bandedColumns { value |= 0x0400 }
            tblPr.insertChild(.word("tblLook", [
                "val": String(format: "%04X", value), "firstRow": flag(look.firstRow), "lastRow": flag(look.lastRow),
                "firstColumn": flag(look.firstColumn), "lastColumn": flag(look.lastColumn),
                "noHBand": flag(!look.bandedRows), "noVBand": flag(!look.bandedColumns),
            ]), at: tblPr.children.count)
        }
    }

    /// Makes a row one of the header rows Word repeats at the top of each page the table runs on to.
    public static func setHeader(in table: inout Table, row: Int, _ isHeader: Bool) {
        guard table.rows.indices.contains(row) else { return }
        table.rows[row].isHeader = isHeader
        table.rows[row].preservedPropertiesXML = DOCXPatcher.editing(table.rows[row].preservedPropertiesXML ?? "<w:trPr/>") { trPr in
            trPr.children(named: "tblHeader").forEach(trPr.removeChild)
            if isHeader { trPr.insertChild(.word("tblHeader"), at: trPr.children.count) }
            trPr.sortChildren(by: Self.rowPropertyOrder)
        }.flatMap { $0 == "<w:trPr/>" ? nil : $0 }
    }

    // MARK: - Patching the kept properties

    public static let cellPropertyOrder = [
        "cnfStyle", "tcW", "gridSpan", "hMerge", "vMerge", "tcBorders", "shd", "noWrap", "tcMar", "textDirection",
        "tcFitText", "vAlign", "hideMark", "headers", "cellIns", "cellDel", "cellMerge", "tcPrChange",
    ]
    public static let tablePropertyOrder = [
        "tblStyle", "tblpPr", "tblOverlap", "bidiVisual", "tblStyleRowBandSize", "tblStyleColBandSize", "tblW", "jc",
        "tblCellSpacing", "tblInd", "tblBorders", "shd", "tblLayout", "tblCellMar", "tblLook", "tblCaption",
        "tblDescription", "tblPrChange",
    ]
    public static let rowPropertyOrder = [
        "cnfStyle", "divId", "gridBefore", "gridAfter", "wBefore", "wAfter", "cantSplit", "trHeight", "tblHeader",
        "tblCellSpacing", "jc", "hidden", "ins", "del", "trPrChange",
    ]

    private static func patchCell(_ xml: String, _ edit: (XMLElement) -> Void) -> String? {
        DOCXPatcher.editing(xml) { tcPr in
            edit(tcPr)
            tcPr.sortChildren(by: cellPropertyOrder)
        }.flatMap { $0 == "<w:tcPr/>" ? nil : $0 }
    }

    private static func patchTable(_ xml: String?, _ edit: (XMLElement) -> Void) -> String? {
        DOCXPatcher.editing(xml ?? BodyWriter.defaultTableProperties) { tblPr in
            edit(tblPr)
            tblPr.sortChildren(by: tablePropertyOrder)
        } ?? xml
    }

    private static func setSpan(_ cell: inout TableCell, _ span: Int) {
        cell.gridSpan = max(1, span)
        cell.preservedPropertiesXML = patchCell(cell.preservedPropertiesXML ?? "<w:tcPr/>") { tcPr in
            tcPr.children(named: "gridSpan").forEach(tcPr.removeChild)
            if span > 1 { tcPr.insertChild(.word("gridSpan", ["val": String(span)]), at: tcPr.children.count) }
        }
    }

    private static func setVerticalMerge(_ cell: inout TableCell, _ merge: TableCell.VerticalMerge?) {
        cell.verticalMerge = merge
        cell.preservedPropertiesXML = patchCell(cell.preservedPropertiesXML ?? "<w:tcPr/>") { tcPr in
            tcPr.children(named: "vMerge").forEach(tcPr.removeChild)
            switch merge {
            case .restart?: tcPr.insertChild(.word("vMerge", ["val": "restart"]), at: tcPr.children.count)
            case .continue?: tcPr.insertChild(.word("vMerge"), at: tcPr.children.count)
            case nil: break
            }
        }
    }

    /// Cell widths written for the old columns would fight the new grid.
    private static func clearWidths(_ table: inout Table) {
        for row in table.rows.indices {
            for cell in table.rows[row].cells.indices {
                table.rows[row].cells[cell].preferredWidth = nil
                table.rows[row].cells[cell].preferredFraction = nil
                table.rows[row].cells[cell].preservedPropertiesXML = table.rows[row].cells[cell].preservedPropertiesXML
                    .flatMap { patchCell($0) { tcPr in tcPr.children(named: "tcW").forEach(tcPr.removeChild) } }
            }
        }
    }
}
