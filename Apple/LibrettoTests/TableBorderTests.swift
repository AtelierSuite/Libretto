import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Table cell borders")
struct TableBorderTests {
    private static func cell(_ text: String, _ properties: String = "") -> String {
        "<w:tc><w:tcPr><w:tcW w:w=\"3000\" w:type=\"dxa\"/>\(properties)</w:tcPr><w:p><w:r><w:t>\(text)</w:t></w:r></w:p></w:tc>"
    }

    private func table(properties: String, rows: [[String]]) throws -> (Table, StyleSheet) {
        let body = """
            <w:tbl><w:tblPr>\(properties)</w:tblPr><w:tblGrid><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/></w:tblGrid>\
            \(rows.map { "<w:tr>" + $0.joined() + "</w:tr>" }.joined())</w:tbl>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(let table) = document.body[0] else { throw DOCXError.missingBody }
        return (table, document.styles)
    }

    private static let thickOutside = """
        <w:tblBorders><w:top w:val="single" w:sz="18" w:color="1F3864"/><w:left w:val="single" w:sz="18" w:color="1F3864"/>\
        <w:bottom w:val="single" w:sz="18" w:color="1F3864"/><w:right w:val="single" w:sz="18" w:color="1F3864"/>\
        <w:insideH w:val="dotted" w:sz="4" w:color="auto"/><w:insideV w:val="nil"/></w:tblBorders>
        """

    @Test("A table's outside and inside lines go to the sides of each cell they fall on")
    func tableLines() throws {
        let (table, styles) = try table(properties: Self.thickOutside, rows: [
            [Self.cell("A"), Self.cell("B")], [Self.cell("C"), Self.cell("D")],
        ])
        #expect(table.borders?.sides[.insideV] == .some(nil))
        let cells = TableStyling.resolvedAppearances(of: table, styles: styles)
        #expect(cells[0][0].borders[.top]?.size == 18)
        #expect(cells[0][0].borders[.left]?.colorHex == "1F3864")
        #expect(cells[0][0].borders[.bottom]?.style == "dotted")
        #expect(cells[0][0].borders[.right] == nil)
        #expect(cells[1][1].borders[.top]?.style == "dotted")
        #expect(cells[1][1].borders[.bottom]?.size == 18)
        #expect(cells[1][1].borders[.right]?.size == 18)
    }

    @Test("A cell's own lines win over the table's, and over its neighbour's where they meet")
    func cellLines() throws {
        let own = "<w:tcBorders><w:bottom w:val=\"double\" w:sz=\"6\" w:color=\"C00000\"/><w:right w:val=\"nil\"/></w:tcBorders>"
        let (table, styles) = try table(properties: Self.thickOutside, rows: [
            [Self.cell("A", own), Self.cell("B")], [Self.cell("C"), Self.cell("D")],
        ])
        let cells = TableStyling.resolvedAppearances(of: table, styles: styles)
        #expect(cells[0][0].borders[.bottom]?.style == "double")
        #expect(cells[1][0].borders[.top]?.colorHex == "C00000")
        #expect(cells[0][1].borders[.bottom]?.style == "dotted")

        let (plain, plainStyles) = try self.table(properties: "", rows: [[Self.cell("A", own), Self.cell("B")]])
        let lone = TableStyling.resolvedAppearances(of: plain, styles: plainStyles)
        #expect(lone[0][0].borders.keys.map(\.rawValue) == ["bottom"])
        #expect(lone[0][1].borders.isEmpty)
    }

    @Test("A table style's lines are the table's until it has its own, and a table that only says it has lines has them all")
    func styleLines() throws {
        let (styled, styles) = try table(properties: "<w:tblStyle w:val=\"TableGrid\"/>", rows: [[Self.cell("A"), Self.cell("B")]])
        let cells = TableStyling.resolvedAppearances(of: styled, styles: styles)
        #expect(cells[0][0].borders[.top]?.size == 4)
        #expect(cells[0][0].borders[.bottom] == nil)

        let made = Table(rows: [TableRow(cells: [TableCell(blocks: [.paragraph(Paragraph(text: "A"))])])], gridColumns: [3000], hasBorders: true)
        #expect(TableStyling.resolvedAppearances(of: made, styles: StyleSheet())[0][0].borders.count == 4)

        var preset = made
        TableEditing.setBorders(in: &preset, .none)
        #expect(TableStyling.resolvedAppearances(of: preset, styles: StyleSheet())[0][0].borders.isEmpty)
    }

    @Test("A cell's vertical alignment and margins are read, over the table's margins")
    func alignmentAndMargins() throws {
        let margins = "<w:tblCellMar><w:left w:w=\"200\" w:type=\"dxa\"/><w:right w:w=\"200\" w:type=\"dxa\"/></w:tblCellMar>"
        let own = "<w:tcMar><w:top w:w=\"240\" w:type=\"dxa\"/><w:start w:w=\"480\" w:type=\"dxa\"/></w:tcMar><w:vAlign w:val=\"center\"/>"
        let (table, styles) = try table(properties: margins, rows: [[Self.cell("A", own), Self.cell("B", "<w:vAlign w:val=\"bottom\"/>")]])
        let cells = TableStyling.resolvedAppearances(of: table, styles: styles)
        #expect(cells[0][0].verticalAlignment == .center)
        #expect(cells[0][1].verticalAlignment == .bottom)
        #expect(cells[0][0].margins == CellAppearance.Margins(top: 12, left: 24, bottom: 1.5, right: 10))
        #expect(cells[0][1].margins == CellAppearance.Margins(top: 1.5, left: 10, bottom: 1.5, right: 10))
    }
}
