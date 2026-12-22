import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Table structure")
struct TableStructureTests {
    /// A table of `rows` by `columns`, each cell's text its position.
    private func table(_ rows: Int, _ columns: Int) -> Table {
        Table(
            rows: (0..<rows).map { row in
                TableRow(cells: (0..<columns).map { column in
                    TableCell(blocks: [.paragraph(Paragraph(text: "\(row)\(column)"))])
                })
            },
            gridColumns: Array(repeating: 1440, count: columns), preservedPropertiesXML: nil, styleID: nil, hasBorders: true
        )
    }

    private func texts(_ table: Table) -> [[String]] {
        table.rows.map { $0.cells.map(\.plainText) }
    }

    private func written(_ table: Table) throws -> (xml: String, reread: Table) {
        var document = WordDocument()
        document.body = [.table(table), .paragraph(Paragraph())]
        let parts = try ZipArchive.entries(in: DOCXWriter.data(from: document))
        let reread = try DOCXReader.document(fromParts: parts)
        guard case .table(let back) = reread.body[0] else { throw CocoaError(.fileReadCorruptFile) }
        return (String(decoding: parts["word/document.xml"]!, as: UTF8.self), back)
    }

    @Test func insertWithinRepeatingHeaders() throws {
        var grid = table(3, 2)
        TableEditing.setHeader(in: &grid, row: 0, true)
        TableEditing.setHeader(in: &grid, row: 1, true)
        TableEditing.insertRow(in: &grid, at: 0, below: true)
        TableEditing.insertRow(in: &grid, at: 2, below: true)
        let saved = try written(grid)
        #expect(saved.reread.rows.map(\.isHeader) == [true, true, true, false, false])
        #expect(texts(saved.reread) == [["00", "01"], ["", ""], ["10", "11"], ["", ""], ["20", "21"]])
    }

    @Test("Rows and columns go in anywhere, and come out")
    func rowsAndColumns() {
        var table = table(2, 2)
        TableEditing.insertRow(in: &table, at: 0, below: true)
        TableEditing.insertColumn(in: &table, at: 0, after: false)
        #expect(texts(table) == [["", "00", "01"], ["", "", ""], ["", "10", "11"]])
        #expect(table.gridColumns.count == 3)
        #expect(table.gridColumns.reduce(0, +) == 2880)
        TableEditing.deleteRow(in: &table, at: 1)
        TableEditing.deleteColumn(in: &table, at: 0)
        #expect(texts(table) == [["00", "01"], ["10", "11"]])
    }

    @Test("Merged cells span and continue, gather their text, and split back")
    func mergeAndSplit() throws {
        var table = table(3, 3)
        #expect(!TableEditing.canMerge(table, rows: 0...0, columns: 0...0))
        TableEditing.merge(in: &table, rows: 0...1, columns: 0...1)
        #expect(table.rows[0].cells[0].gridSpan == 2)
        #expect(table.rows[0].cells[0].verticalMerge == .restart)
        #expect(table.rows[1].cells[0].verticalMerge == .continue)
        #expect(table.rows[0].cells[0].plainText == "00\n01\n10\n11")
        #expect(texts(table)[2] == ["20", "21", "22"])
        // Half of the merged cell cannot be merged with what is beside it.
        #expect(!TableEditing.canMerge(table, rows: 0...0, columns: 1...2))

        let (xml, reread) = try written(table)
        #expect(xml.contains("<w:tcPr><w:gridSpan w:val=\"2\"/><w:vMerge w:val=\"restart\"/></w:tcPr>"))
        #expect(xml.contains("<w:tcPr><w:gridSpan w:val=\"2\"/><w:vMerge/></w:tcPr>"))
        #expect(reread.rows[1].cells[0].verticalMerge == .continue)

        TableEditing.split(in: &table, at: CellPosition(row: 0, column: 0))
        #expect(table.rows.allSatisfy { $0.cells.count == 3 && $0.cells.allSatisfy { $0.gridSpan == 1 && $0.verticalMerge == nil } })
    }

    @Test("Inserting a column inside a spanning cell widens it")
    func columnInsideSpan() {
        var table = table(2, 3)
        TableEditing.merge(in: &table, rows: 0...0, columns: 0...1)
        TableEditing.insertColumn(in: &table, at: 0, after: true)
        #expect(table.rows[0].cells[0].gridSpan == 3)
        #expect(table.rows[1].cells.count == 4)
    }

    @Test("Shading, borders, a style, its look, widths and header rows are written into the table's properties")
    func appearance() throws {
        var table = table(2, 2)
        var styles = WordDocument().styles
        let style = styles.ensureTableStyle(BuiltInTableStyle.gridAccent.rawValue)
        TableEditing.setStyle(in: &table, styleID: style, styles: styles)
        var look = table.look
        look.bandedRows = false
        TableEditing.setLook(in: &table, look)
        TableEditing.setShading(in: &table, cells: [CellPosition(row: 1, column: 1)], hex: "FFF2CC")
        TableEditing.setHeader(in: &table, row: 0, true)
        TableEditing.setColumnWidth(in: &table, column: 0, to: 2880)
        #expect(table.hasBorders)

        let (xml, reread) = try written(table)
        #expect(xml.contains("<w:tblPr><w:tblStyle w:val=\"GridTable4-Accent1\"/>"))
        #expect(xml.contains("w:noHBand=\"1\""))
        #expect(xml.contains("<w:trPr><w:tblHeader/></w:trPr>"))
        #expect(xml.contains("w:fill=\"FFF2CC\""))
        #expect(reread.gridColumns == [2880, 1440])
        #expect(reread.rows[0].isHeader)
        #expect(reread.rows[1].cells[1].shadingHex == "FFF2CC")
        #expect(!reread.look.bandedRows)

        TableEditing.setBorders(in: &table, .none)
        #expect(!table.hasBorders)
        #expect(try written(table).xml.contains("<w:insideV w:val=\"nil\"/>"))
    }

    @Test("A table keeps headers and linked body rows together across pages")
    func keptRows() throws {
        var document = WordSpacingTests.document(count: 20, line: 20, textHeight: 500)
        var grid = table(20, 1)
        for index in grid.rows.indices {
            grid.rows[index].isHeader = index < 2
            grid.rows[index].height = 640
            grid.rows[index].isHeightExact = true
            if [2, 13, 14].contains(index) {
                var paragraph = Paragraph(text: "Keep")
                paragraph.properties.keepNext = true
                grid.rows[index].cells[0].blocks = [.paragraph(paragraph)]
            }
        }
        document.body += [.table(grid), .paragraph(Paragraph())]
        let laid = WordSpacingTests.layOut(document)
        let layout = laid.layoutManager
        var pages: [Int] = []
        var heights: [CGFloat] = []
        laid.storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: laid.storage.length)) { value, range, _ in
            guard value is BlockAttachment else { return }
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            pages.append(layout.geometry.page(containing: rect.minY + 1))
            heights.append(rect.height)
        }
        try #require(pages == Array(repeating: 1, count: 13) + Array(repeating: 2, count: 7))
        #expect(heights[13] >= 96)
        #expect(laid.pages == 3)

        var oversized = WordSpacingTests.document(count: 22, line: 20, textHeight: 500)
        for index in grid.rows.indices {
            var paragraph = Paragraph(text: "Linked")
            paragraph.properties.keepNext = true
            grid.rows[index].cells[0].blocks = [.paragraph(paragraph)]
        }
        oversized.body += [.table(grid), .paragraph(Paragraph())]
        let split = WordSpacingTests.layOut(oversized)
        let start = (split.storage.string as NSString).range(of: TextCharacters.attachment).location
        let first = split.layoutManager.glyphIndexForCharacter(at: start)
        let rect = split.layoutManager.lineFragmentRect(forGlyphAt: first, effectiveRange: nil)
        #expect(split.layoutManager.geometry.page(containing: rect.minY + 1) == 1)
        #expect(split.pages == 3)
    }

    @Test("A table style the document lacks is added with its definition")
    func addsTableStyle() throws {
        var document = WordDocument()
        let id = document.styles.ensureTableStyle(BuiltInTableStyle.gridAccent.rawValue)
        let conditions = document.styles.tableConditions(styleID: id)
        #expect(conditions[.firstRow]?.fillHex == "4472C4")
        let styles = String(decoding: try ZipArchive.entries(in: DOCXWriter.data(from: document))["word/styles.xml"]!, as: UTF8.self)
        #expect(styles.contains("w:styleId=\"GridTable4-Accent1\""))
        #expect(!document.styles.tableStyles.contains { $0.id == "TableGrid" && $0.name == "Grid Table 4 Accent 1" })
    }
}

@MainActor
@Suite("Tables across pages")
struct TablePagesTests {
    @Test func tablesInPageMargins() throws {
        let body = """
            <w:tbl><w:tblPr><w:tblW w:type="pct" w:w="6000"/><w:tblInd w:type="dxa" w:w="-640"/></w:tblPr>
            <w:tblGrid><w:gridCol w:w="5600"/></w:tblGrid>
            <w:tr><w:tc><w:p><w:r><w:t>Wide row</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        document.pageSetup.width = 8000
        document.pageSetup.marginLeft = 1200
        document.pageSetup.marginRight = 1200
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(var table) = saved.body[0] else { Issue.record("Missing table"); return }
        let controller = DocumentTextController(document: saved, scheme: .light)
        let row = try #require(controller.textView.textStorage.attribute(.attachment, at: 0, effectiveRange: nil) as? BlockAttachment)
        #expect(row.columnWidths == [336])
        let rect = controller.layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        #expect(abs(rect.minX + 32) < 0.5)
        table.alignment = .center
        #expect(table.pageSpan(in: saved.pageSetup)?.offset == -28)
        table.preferredFraction = 3
        #expect(table.pageSpan(in: saved.pageSetup)?.width == 400)
        var columns = saved.pageSetup
        columns.columns = 2
        #expect(table.pageSpan(in: columns) == nil)
        #expect(table.layoutWidths(available: 100) == [100])
    }

    @Test("Header rows are drawn again at the top of each page a table runs on to")
    func repeatsHeader() throws {
        var table = Table(
            rows: (0..<80).map { row in
                TableRow(cells: [TableCell(blocks: [.paragraph(Paragraph(text: row == 0 ? "Region" : "Row \(row)"))])])
            },
            gridColumns: [4000], preservedPropertiesXML: nil, styleID: nil, hasBorders: true
        )
        TableEditing.setHeader(in: &table, row: 0, true)
        var document = WordDocument()
        document.body = [.table(table), .paragraph(Paragraph())]
        let controller = DocumentTextController(document: document, scheme: .light)
        let layout = controller.layoutManager
        let storage = controller.textView.textStorage
        // The first row on the second page.
        var found: (glyph: Int, rect: CGRect)?
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            guard value is BlockAttachment else { return }
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            if controller.geometry.page(containing: rect.midY) == 1 {
                found = (glyph, rect)
                stop.pointee = true
            }
        }
        let (glyph, rect) = try #require(found)
        let rowHeight = layout.attachmentSize(forGlyphAt: glyph).height
        // Room for the header row above it, as tall as a row.
        #expect(rect.height > rowHeight * 1.8)
        #expect(abs(rect.minY - controller.geometry.textTop(1)) < 1)
    }
}
