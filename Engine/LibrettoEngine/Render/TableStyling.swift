import Foundation

/// How a table's style dresses one of its cells: the header row's fill and
/// bold, the banding, the first column, and so on.
public struct CellAppearance: Equatable, Sendable {
    /// Six-digit RGB; the cell's own shading, else its style's.
    public var fillHex: String?
    public var shadingPattern: ShapePattern?
    public var condition = TableCondition()
    /// The line on each of the cell's four sides, where it has one: its own, its style's or the
    /// table's, and the heavier of its own and its neighbour's where they meet.
    public var borders: [TableBorders.Side: BorderLine] = [:]
    public var verticalAlignment = TableCell.VerticalAlignment.top
    /// Points between the cell's edges and its text.
    public var margins = Margins()

    public struct Margins: Equatable, Sendable {
        public var top = 1.5
        public var left = 5.4
        public var bottom = 1.5
        public var right = 5.4

        public init(top: Double = 1.5, left: Double = 5.4, bottom: Double = 1.5, right: Double = 5.4) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }
    }

    public func paragraphDefaults(_ defaults: ParagraphProperties, first: Bool, last: Bool) -> ParagraphProperties {
        var base = defaults
        // The document's inter-paragraph spacing is not extra padding at the cell edges.
        if first { base.spacingBefore = nil }
        if last { base.spacingAfter = nil }
        return base.merged(with: condition.paragraphProperties)
    }

    public init(fillHex: String? = nil, condition: TableCondition = TableCondition()) {
        self.fillHex = fillHex
        self.condition = condition
    }
}

public enum TableStyling: Sendable {
    /// Each cell's appearance, row by row, column by column.
    public static func appearances(of table: Table, styles: StyleSheet) -> [[CellAppearance]] {
        let conditions = styles.tableConditions(styleID: table.styleID)
        let look = table.look
        let rowCount = table.rows.count
        // Bands count from after the header row, and alternate one row at a time.
        let bandedRows = look.firstRow ? 1 : 0
        return table.rows.enumerated().map { rowIndex, row in
            let cellCount = row.cells.count
            return row.cells.enumerated().map { cellIndex, cell in
                var kinds: [TableCondition.Kind] = [.wholeTable]
                let isFirstRow = look.firstRow && rowIndex == 0
                let isLastRow = look.lastRow && rowIndex == rowCount - 1 && rowCount > 1
                let isFirstColumn = look.firstColumn && cellIndex == 0
                let isLastColumn = look.lastColumn && cellIndex == cellCount - 1 && cellCount > 1
                let bandColumn = cellIndex - (look.firstColumn ? 1 : 0)
                if look.bandedColumns, !isFirstColumn, !isLastColumn, bandColumn >= 0 {
                    kinds.append(bandColumn % 2 == 0 ? .band1Vert : .band2Vert)
                }
                let bandRow = rowIndex - bandedRows
                if look.bandedRows, !isFirstRow, !isLastRow, bandRow >= 0 {
                    kinds.append(bandRow % 2 == 0 ? .band1Horz : .band2Horz)
                }
                if isFirstColumn { kinds.append(.firstCol) }
                if isLastColumn { kinds.append(.lastCol) }
                if isFirstRow { kinds.append(.firstRow) }
                if isLastRow { kinds.append(.lastRow) }
                if isFirstRow, isFirstColumn { kinds.append(.nwCell) }
                if isFirstRow, isLastColumn { kinds.append(.neCell) }
                if isLastRow, isFirstColumn { kinds.append(.swCell) }
                if isLastRow, isLastColumn { kinds.append(.seCell) }

                var appearance = CellAppearance()
                for kind in kinds {
                    guard let condition = conditions[kind] else { continue }
                    appearance.condition = appearance.condition.merged(with: condition)
                }
                appearance.fillHex = cell.shadingHex ?? appearance.condition.fillHex
                appearance.shadingPattern = cell.shadingHex == nil ? appearance.condition.shadingPattern : cell.shadingPattern
                appearance.verticalAlignment = cell.verticalAlignment ?? appearance.condition.verticalAlignment ?? .top
                return appearance
            }
        }
    }

    /// Each cell's appearance with its lines and margins worked out, row by row.
    public static func resolvedAppearances(of table: Table, styles: StyleSheet) -> [[CellAppearance]] {
        var appearances = appearances(of: table, styles: styles)
        var tableLines = (styles.tableBorders(styleID: table.styleID) ?? TableBorders()).merged(with: table.borders)
        if tableLines.sides.isEmpty, table.hasBorders {
            // A table that only says it has lines has them all round every cell.
            let line: BorderLine? = BorderLine(style: "single", size: 6, colorHex: table.borderColorHex, space: 0)
            tableLines = TableBorders(sides: Dictionary(uniqueKeysWithValues: TableBorders.Side.allCases.map { ($0, line) }))
        }
        let tableMargins = (styles.tableCellMargins(styleID: table.styleID) ?? CellMargins()).merged(with: table.cellMargins)
        let columnCount = table.columnCount
        let sides: [TableBorders.Side] = [.top, .left, .bottom, .right]

        /// A side's line, and whether the cell itself asked for it.
        struct Edge {
            var line: BorderLine?
            var isOwn = false
        }
        var starts: [[Int]] = []
        var edges: [[[TableBorders.Side: Edge]]] = []
        for (rowIndex, row) in table.rows.enumerated() {
            let lines = tableLines.merged(with: row.borders)
            var column = 0
            var rowStarts: [Int] = []
            var rowEdges: [[TableBorders.Side: Edge]] = []
            for (cellIndex, cell) in row.cells.enumerated() {
                let end = column + max(1, cell.gridSpan)
                let isOuter: [TableBorders.Side: Bool] = [
                    .top: rowIndex == 0, .bottom: rowIndex == table.rows.count - 1, .left: column == 0, .right: end >= columnCount,
                ]
                let styled = appearances[rowIndex][cellIndex].condition.borders
                var cellEdges: [TableBorders.Side: Edge] = [:]
                for side in sides {
                    let inside: TableBorders.Side = side == .top || side == .bottom ? .insideH : .insideV
                    if let own = cell.borders?.sides[side] {
                        cellEdges[side] = Edge(line: own, isOwn: true)
                    } else if let line = styled?.sides[side] ?? (isOuter[side] == true ? nil : styled?.sides[inside]) {
                        cellEdges[side] = Edge(line: line)
                    } else {
                        cellEdges[side] = Edge(line: (lines.sides[isOuter[side] == true ? side : inside] ?? nil))
                    }
                }
                rowStarts.append(column)
                rowEdges.append(cellEdges)
                column = end

                let margins = tableMargins.merged(with: cell.margins)
                var points = CellAppearance.Margins()
                if let top = margins.top { points.top = Double(top) / 20 }
                if let left = margins.left { points.left = Double(left) / 20 }
                if let bottom = margins.bottom { points.bottom = Double(bottom) / 20 }
                if let right = margins.right { points.right = Double(right) / 20 }
                if table.rightToLeft { (points.left, points.right) = (points.right, points.left) }
                appearances[rowIndex][cellIndex].margins = points
            }
            starts.append(rowStarts)
            edges.append(rowEdges)
        }

        /// The cell of a row that covers a column.
        func cell(inRow row: Int, covering column: Int) -> Int? {
            guard table.rows.indices.contains(row) else { return nil }
            return starts[row].lastIndex { $0 <= column }
        }
        func heavier(_ mine: Edge, _ other: Edge?) -> BorderLine? {
            guard let other else { return mine.line }
            if mine.isOwn != other.isOwn { return mine.isOwn ? mine.line : other.line }
            return (other.line?.size ?? -1) > (mine.line?.size ?? -1) ? other.line : mine.line
        }
        for rowIndex in table.rows.indices {
            for cellIndex in table.rows[rowIndex].cells.indices {
                let mine = edges[rowIndex][cellIndex]
                let column = starts[rowIndex][cellIndex]
                let above = cell(inRow: rowIndex - 1, covering: column).flatMap { edges[rowIndex - 1][$0][.bottom] }
                let below = cell(inRow: rowIndex + 1, covering: column).flatMap { edges[rowIndex + 1][$0][.top] }
                let before = cellIndex > 0 ? edges[rowIndex][cellIndex - 1][.right] : nil
                let after = cellIndex + 1 < edges[rowIndex].count ? edges[rowIndex][cellIndex + 1][.left] : nil
                var drawn: [TableBorders.Side: BorderLine] = [:]
                for (side, neighbour) in [(TableBorders.Side.top, above), (.bottom, below), (.left, before), (.right, after)] {
                    let otherRow = side == .top ? rowIndex - 1 : side == .bottom ? rowIndex + 1 : rowIndex
                    let separated = table.rows[rowIndex].spacing(in: table) > 0
                        || (table.rows.indices.contains(otherRow) && table.rows[otherRow].spacing(in: table) > 0)
                    if let line = heavier(mine[side] ?? Edge(), separated ? nil : neighbour) { drawn[side] = line }
                }
                if table.rightToLeft {
                    let left = drawn[.left]
                    drawn[.left] = drawn[.right]
                    drawn[.right] = left
                }
                appearances[rowIndex][cellIndex].borders = drawn
            }
        }
        for merge in table.verticalMerges {
            let head = merge[0]
            let base = appearances[head.row][head.cell]
            for part in merge.dropLast() { appearances[part.row][part.cell].borders[.bottom] = nil }
            for part in merge.dropFirst() {
                var appearance = appearances[part.row][part.cell]
                appearance.borders[.top] = nil
                appearance.fillHex = base.fillHex
                appearance.shadingPattern = base.shadingPattern
                for side in [TableBorders.Side.left, .right] {
                    if let line = base.borders[side] { appearance.borders[side] = line }
                }
                appearances[part.row][part.cell] = appearance
            }
        }
        return appearances
    }

    #if canImport(UIKit) || canImport(AppKit)
    /// A context whose defaults carry the cell's table style formatting,
    /// which Word places above the document's defaults and below its styles.
    public static func context(_ context: RenderContext, for appearance: CellAppearance) -> RenderContext {
        var styled = context
        styled.backgroundHex = appearance.fillHex
        styled.styles.defaultRunStyle = context.styles.defaultRunStyle.merged(with: appearance.condition.runStyle)
        styled.styles.defaultParagraphProperties = context.styles.defaultParagraphProperties
            .merged(with: appearance.condition.paragraphProperties)
        return styled
    }
    #endif
}
