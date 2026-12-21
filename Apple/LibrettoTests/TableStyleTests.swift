import Foundation
import CoreGraphics
import UIKit
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Table styles")
struct TableStyleTests {
    @Test func contextualCellSpacing() throws {
        var first = Paragraph(text: "First")
        first.properties.contextualSpacing = true
        first.properties.spacingBefore = 240
        first.properties.spacingAfter = 360
        var second = Paragraph(text: "Second")
        second.properties = first.properties
        let cell = TableCell(blocks: [.paragraph(first), .paragraph(second)])
        let context = RenderContext(document: WordDocument(), scheme: .light, images: ImageStore())
        let text = TableRenderer.cellText(cell, context: context)
        let a = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let b = try #require(text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        #expect(a.paragraphSpacingBefore == 12 && a.paragraphSpacing == 0)
        #expect(b.paragraphSpacingBefore == 0 && b.paragraphSpacing == 18)
    }

    @Test func outerParagraphSpacing() throws {
        let context = RenderContext(document: WordDocument(), scheme: .light, images: ImageStore())
        func height(before: Int, after: Int, exact: Bool = false) throws -> CGFloat {
            var text = Paragraph(text: "Record")
            text.properties.spacingBefore = before
            text.properties.spacingAfter = after
            var row = TableRow(cells: [TableCell(blocks: [.paragraph(text)])])
            if exact {
                row.isHeightExact = true
                row.height = 600
            }
            let table = Table(rows: [row], gridColumns: [4000], hasBorders: false)
            return try #require(TableRenderer.rowImages(table, context: context).first?.image.size.height)
        }
        let base = try height(before: 0, after: 0)
        #expect(try height(before: 80, after: 240) == base + 16)
        #expect(try height(before: 80, after: 240, exact: true) == height(before: 0, after: 0, exact: true))
    }

    @Test(arguments: [false, true])
    func rowBreaks(_ keep: Bool) throws {
        let rows = (0..<3).map { row in
            let paragraphs = (0..<6).map { index in
                """
                <w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="320" w:lineRule="exact"/></w:pPr>
                <w:r><w:t>Item \(6 * row + index + 1)</w:t></w:r></w:p>
                """
            }.joined()
            return "<w:tr><w:trPr><w:cantSplit w:val=\"\(keep ? 1 : 0)\"/></w:trPr><w:tc>\(paragraphs)</w:tc></w:tr>"
        }.joined()
        let xml = "<w:tbl><w:tblGrid><w:gridCol w:w=\"4000\"/></w:tblGrid>\(rows)</w:tbl>"
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: xml))
        document.pageSetup.height = 4800
        document.pageSetup.marginTop = 720
        document.pageSetup.marginBottom = 720
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(let table) = saved.body.first else { Issue.record("Lost table"); return }
        #expect(table.rows.map(\.cannotSplit) == Array(repeating: keep, count: 3))
        #expect(table.rows.flatMap(\.cells).flatMap(\.blocks).count == 18)
        #expect(PrintedPages(document: saved).count == (keep ? 3 : 2))
    }

    @Test func nestedTableOnPage() throws {
        let paragraph = #"<w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="320" w:lineRule="exact"/></w:pPr><w:r><w:t>Line</w:t></w:r></w:p>"#
        let nested = """
        <w:tbl><w:tblGrid><w:gridCol w:w="2800"/></w:tblGrid><w:tr><w:tc>
        <w:tcPr><w:shd w:val="clear" w:fill="FF0000"/></w:tcPr>\(paragraph)\(paragraph)
        </w:tc></w:tr></w:tbl>
        """
        let five = String(repeating: paragraph, count: 5)
        let body = """
        <w:tbl><w:tblGrid><w:gridCol w:w="4000"/></w:tblGrid>
        <w:tr><w:tc>\(five)</w:tc></w:tr>
        <w:tr><w:tc>\(paragraph)\(paragraph)\(nested)\(five)</w:tc></w:tr>
        <w:tr><w:tc>\(String(repeating: paragraph, count: 4))</w:tc></w:tr></w:tbl>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        document.pageSetup.height = 4800
        document.pageSetup.marginTop = 720
        document.pageSetup.marginBottom = 720
        guard case .table(let table) = document.body.first else { Issue.record("Missing table"); return }
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let rows = TableRenderer.renderedRows(table, context: context, onPage: true).filter { $0.rowID == table.rows[1].id }
        try #require(rows.count > 1)
        let shaded = rows.filter { part in
            guard let image = part.image.cgImage else { return false }
            let pixels = PageSnapshots.pixels(image)
            return stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 200 && pixels[$0 + 1] < 50 && pixels[$0 + 2] < 50 }
        }
        #expect(shaded.count == 1)
        #expect(PrintedPages(document: document).count == 2)
    }

    @Test func oversizedRow() throws {
        var document = WordDocument()
        let paragraphs = (1...140).map { Block.paragraph(Paragraph(text: "Line \($0) — 日本語")) }
        let cell = TableCell(blocks: paragraphs)
        let short = TableCell(blocks: [.paragraph(Paragraph(text: "Label"))])
        let row = TableRow(cells: [cell, short])
        let table = Table(rows: [row], gridColumns: [3600, 1200], hasBorders: false)
        document.body = [.table(table), .paragraph(Paragraph())]
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let text = TableRenderer.cellText(cell, context: context)
        let slices = TableRenderer.slices(text, size: CGSize(width: 160, height: 280))
        try #require(slices.count > 2)
        let combined = slices.map { part in
            let range = part.manager.characterRange(forGlyphRange: part.glyphs, actualGlyphRange: nil)
            return (part.storage.string as NSString).substring(with: range)
        }.joined()
        #expect(combined == text.string)
        let rows = TableRenderer.rowImages(table, context: context)
        try #require(rows.count > 2)
        for (index, fragment) in rows.enumerated() {
            #expect(fragment.rowID == row.id)
            #expect(fragment.image.size.height <= context.contentHeight)
            let image = try #require(fragment.image.cgImage)
            let pixels = PageSnapshots.pixels(image)
            func ink(_ right: Bool) -> Bool {
                stride(from: 0, to: pixels.count, by: 4).contains { offset in
                    let x = (offset / 4) % image.width
                    return (x > image.width * 3 / 4) == right && pixels[offset] < 100
                }
            }
            #expect(ink(false))
            #expect(ink(true) == (index == 0))
        }
        let rendered = DocumentRenderer.render(document.body, context: context, finalSection: document.pageSetup)
        let read = AttributedReader.blocks(from: rendered.string, finalParagraph: rendered.finalParagraph,
                                          trailingMarkers: rendered.trailingMarkers)
        #expect(read.blocks == document.body)
        #expect(PrintedPages(document: document).count >= rows.count)
    }

    @Test func mergedAlignment() throws {
        let rows = (0..<3).map { index -> TableRow in
            var cell = TableCell(blocks: [.paragraph(Paragraph(text: index == 0 ? "Group" : ""))])
            cell.verticalMerge = index == 0 ? .restart : .continue
            var row = TableRow(cells: [cell])
            row.height = 720
            row.isHeightExact = true
            return row
        }
        var table = Table(rows: rows, gridColumns: [2000], hasBorders: false)
        let context = RenderContext(document: WordDocument(), scheme: .light, images: ImageStore())
        let positions: [TableCell.VerticalAlignment] = [.top, .center, .bottom]
        for (target, alignment) in positions.enumerated() {
            table.rows[0].cells[0].verticalAlignment = alignment
            for (index, row) in TableRenderer.rowImages(table, context: context).enumerated() {
                let image = try #require(row.image.cgImage)
                let pixels = PageSnapshots.pixels(image)
                let hasText = stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] < 120 }
                #expect(hasText == (target == index))
            }
        }
    }

    @Test func visualOrder() throws {
        let xml = """
        <w:tbl><w:tblPr><w:bidiVisual/><w:tblInd w:w="360" w:type="dxa"/><w:tblLayout w:type="fixed"/></w:tblPr>
        <w:tblGrid><w:gridCol w:w="1200"/><w:gridCol w:w="1600"/><w:gridCol w:w="2000"/></w:tblGrid>
        <w:tr><w:tc><w:tcPr><w:gridSpan w:val="2"/><w:tcBorders><w:left w:val="single" w:sz="16" w:color="FF0000"/></w:tcBorders>
        <w:tcMar><w:left w:type="dxa" w:w="360"/><w:right w:type="dxa" w:w="120"/></w:tcMar></w:tcPr><w:p><w:r><w:t>First</w:t></w:r></w:p></w:tc>
        <w:tc><w:p><w:r><w:t>Last</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: xml))
        guard case .table(var table) = document.body[0] else { Issue.record("Missing table"); return }
        let anchored = xml.replacingOccurrences(of: "<w:tblPr>", with: #"<w:tblPr><w:tblpPr w:tblpXSpec="left"/>"#)
        let placed = try DOCXReader.document(fromParts: Fixtures.parts(body: anchored))
        guard case .table(let floating) = placed.body[0] else { Issue.record("Missing positioned table"); return }
        #expect(floating.visualAlignment == .leading && floating.rightToLeft)
        let widths = TableRenderer.columnWidths(table, availableWidth: 480)
        let first = TableRenderer.cellBounds(table, widths: widths, column: 0, span: 2)
        let last = TableRenderer.cellBounds(table, widths: widths, column: 2, span: 1)
        #expect(first.x == 100 && first.width == 140)
        #expect(last.x == 0 && last.width == 100)
        #expect(table.visualAlignment == .trailing)
        let appearance = TableStyling.resolvedAppearances(of: table, styles: document.styles)[0][0]
        #expect(appearance.borders[.right]?.size == 16)
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let image = try #require(TableRenderer.rowImages(table, context: context).first?.image.cgImage)
        let pixels = PageSnapshots.pixels(image)
        let rightEdge = (image.width - 4..<image.width).contains { x in
            let offset = (image.height / 2 * image.width + x) * 4
            return pixels[offset] > 200 && pixels[offset + 1] < 100 && pixels[offset + 2] < 100
        }
        #expect(rightEdge)
        #expect(appearance.margins.right == 18 && appearance.margins.left == 6)
        let position = CellPosition(row: 0, column: 0)
        TableEditing.format(.tableLeft, in: &table, from: position, to: position)
        document.body[0] = .table(table)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(let saved) = reopened.body[0] else { Issue.record("Missing saved table"); return }
        #expect(saved.visualAlignment == .leading && saved.rightToLeft)
        #expect(saved.rows[0].cells[0].plainText == "First")
    }

    @Test func automaticColumns() throws {
        func xml(_ mode: String) -> String {
            """
            <w:tbl><w:tblPr><w:tblW w:type="dxa" w:w="4800"/><w:tblLayout w:type="\(mode)"/></w:tblPr>
            <w:tblGrid><w:gridCol w:w="2400"/><w:gridCol w:w="2400"/></w:tblGrid><w:tr>
            <w:tc><w:tcPr><w:tcW w:type="pct" w:w="25%"/></w:tcPr><w:p><w:r><w:t>WWWWWWWWWW</w:t></w:r></w:p></w:tc>
            <w:tc><w:p><w:r><w:t>OK</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
            """
        }
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: xml("autofit") + xml("fixed")))
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        guard case .table(var automatic) = document.body[0], case .table(let fixed) = document.body[1] else {
            Issue.record("Missing tables")
            return
        }
        #expect(TableRenderer.columnWidths(fixed, context: context) == [60, 180])
        let fitted = TableRenderer.columnWidths(automatic, context: context)
        #expect(fitted[0] > 80)
        #expect(abs(fitted.reduce(0, +) - 240) < 0.01)
        TableEditing.setColumnWidth(in: &automatic, column: 0, to: 1600)
        #expect(TableRenderer.columnWidths(automatic, context: context) == [80, 120])
        var resized = document
        resized.body[0] = .table(automatic)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: resized))
        guard case .table(let saved) = reopened.body[0] else { Issue.record("Missing resized table"); return }
        #expect(!saved.autoFit)
        #expect(saved.rows[0].cells[0].preferredFraction == nil)
        #expect(TableRenderer.columnWidths(saved, context: context) == [80, 120])
    }

    @Test func rowSpacing() throws {
        let row = """
        <w:tc><w:tcPr><w:tcBorders><w:right w:val="single" w:sz="8"/></w:tcBorders></w:tcPr><w:p/></w:tc>
        <w:tc><w:tcPr><w:tcBorders><w:left w:val="single" w:sz="24"/></w:tcBorders></w:tcPr><w:p/></w:tc>
        """
        let body = """
        <w:tbl><w:tblPr><w:tblCellSpacing w:w="120" w:type="dxa"/></w:tblPr>
        <w:tblGrid><w:gridCol w:w="1800"/><w:gridCol w:w="1800"/></w:tblGrid>
        <w:tr>\(row)</w:tr><w:tr><w:trPr><w:tblCellSpacing w:w="0"/></w:trPr>\(row)</w:tr></w:tbl>
        """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(let table)? = document.body.first else { Issue.record("Missing table"); return }
        let cells = TableStyling.resolvedAppearances(of: table, styles: document.styles)
        #expect(cells[0][0].borders[.right]?.size == 8)
        #expect(cells[1][0].borders[.right]?.size == 24)
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let heights = TableRenderer.rowImages(table, context: context).map { $0.image.size.height }
        #expect(heights[0] - heights[1] == 5)
    }

    @MainActor @Test func rotatedLayoutTable() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Web/engine/tests/RotatedTable.pages")
        let document = try PagesReader.document(from: Data(contentsOf: url))
        let copy = try DOCXReader.document(from: DOCXWriter.data(from: document))
        for source in [document, copy] {
            let controller = DocumentTextController(document: source, scheme: .light)
            let rows = controller.layoutManager.placedFloats.filter(\.isTableRow)
            #expect(rows.count == 4)
            let first = try #require(rows.first)
            #expect(abs(first.tableTransform.b - 0.5) < 0.001)
            for row in rows {
                let point = CGPoint(x: row.frame.minX + 20, y: row.frame.midY).applying(row.tableTransform)
                #expect(rows.filter { $0.contains(point) }.map(\.location) == [row.location])
                #expect(abs(row.tableTransform.ty - first.tableTransform.ty) < 0.001)
            }
        }
    }

    @MainActor @Test func floatingTable() throws {
        let body = """
        <w:tbl><w:tblPr><w:tblpPr w:horzAnchor="margin" w:vertAnchor="text" w:tblpXSpec="right"
        w:tblpY="240" w:topFromText="120" w:bottomFromText="180" w:leftFromText="240" w:rightFromText="360"/>
        <w:tblOverlap w:val="never"/><w:tblW w:type="dxa" w:w="1800"/><w:tblLayout w:type="fixed"/></w:tblPr>
        <w:tblGrid><w:gridCol w:w="1800"/></w:tblGrid>
        <w:tr><w:trPr><w:trHeight w:hRule="exact" w:val="1080"/></w:trPr>
        <w:tc><w:tcPr><w:shd w:fill="CDE7FF"/></w:tcPr><w:p/></w:tc></w:tr></w:tbl>
        <w:p><w:r><w:t>\(String(repeating: "Words beside an anchored table. ", count: 30))</w:t></w:r></w:p>
        """
        let doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(let table) = doc.body.first else { Issue.record("Missing table"); return }
        let controller = DocumentTextController(document: doc, scheme: .light)
        let layout = controller.layoutManager
        let frame = try #require(layout.placedFloats.first(where: \.isTableRow)?.frame)
        #expect(abs(frame.maxX - doc.pageSetup.contentWidth) < 1)
        #expect(abs(frame.minY - 12) < 1)
        var beside = false, below = false
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, used, _, _, _ in
            if used.width > 0 && used.midY > frame.minY && used.midY < frame.maxY {
                beside = true
                #expect(used.maxX <= frame.minX - 11)
            }
            if used.minY > frame.maxY + 9 && used.maxX > frame.minX { below = true }
        }
        #expect(beside && below)
        controller.beginCellEditing(table: table, at: CellPosition(row: 0, column: 0))
        let editor = try #require(controller.cellSession?.editor)
        #expect(abs(editor.frame.minX - frame.minX) < 1)
        #expect(abs(editor.frame.minY - frame.minY) < 1)
        editor.insertText("Edited")
        controller.endCellEditing()
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: controller.document))
        guard case .table(let edited) = saved.body.first else { Issue.record("Lost table"); return }
        #expect(edited.rows[0].cells[0].plainText == "Edited")
        #expect(edited.position == table.position)
        let page = try #require(PrintedPages(document: saved).image(0, scale: 1))
        let pixels = PageSnapshots.pixels(page)
        let x = Int(frame.midX + Double(doc.pageSetup.marginLeft) / 20)
        let y = Int(frame.midY + Double(doc.pageSetup.marginTop) / 20)
        let index = 4 * (y * page.width + x)
        #expect(Int(pixels[index + 2]) > Int(pixels[index]) + 30)
        let full = try DOCXReader.document(fromParts: Fixtures.parts(body: body.replacingOccurrences(of: "1800", with: "10080")
            .replacingOccurrences(of: "tblpY=\"240\"", with: "tblpY=\"0\"")))
        let wide = DocumentTextController(document: full, scheme: .light)
        for _ in 0..<2 {
            wide.relayout()
            let placed = try #require(wide.layoutManager.placedFloats.first)
            #expect(abs(placed.frame.minY) < 1)
            let glyph = wide.layoutManager.glyphIndexForCharacter(at: 2)
            let line = wide.layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            #expect(line.minY >= placed.frame.maxY + 8)
        }
    }

    @Test func rowAndTableFormatting() throws {
        let row = "<w:tr><w:trPr><w:cantSplit/></w:trPr><w:tc><w:p/></w:tc></w:tr>"
        let body = """
        <w:tbl><w:tblPr><w:tblpPr w:tblpX="600" w:tblpY="240"/><w:tblInd w:w="120" w:type="dxa"/></w:tblPr>
        <w:tblGrid><w:gridCol w:w="1800"/></w:tblGrid>\(row)\(row)\(row)</w:tbl>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(var table)? = document.body.first else { Issue.record("Missing table"); return }
        let first = CellPosition(row: 0, column: 0), second = CellPosition(row: 1, column: 0)
        TableEditing.format(.tableCenter, in: &table, from: first, to: first)
        TableEditing.format(.row36, in: &table, from: second, to: first)
        TableEditing.format(.rowMinimum, in: &table, from: second, to: second)
        TableEditing.format(.rowSplit, in: &table, from: second, to: first)
        #expect(table.rows.map(\.cannotSplit) == [false, false, true])
        TableEditing.format(.rowKeep, in: &table, from: first, to: first)
        document.body[0] = .table(table)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(let saved)? = reopened.body.first else { Issue.record("Missing saved table"); return }
        #expect(saved.alignment == .center)
        #expect(saved.indent == nil)
        #expect(saved.preservedPropertiesXML?.contains("tblpY=\"240\"") == true)
        #expect(saved.rows.map(\.cannotSplit) == [true, false, true])
        #expect(saved.rows[0].isHeightExact && saved.rows[0].height == 720)
        #expect(saved.rows[0].preservedPropertiesXML?.contains("cantSplit") == true)
        #expect(!saved.rows[1].isHeightExact && saved.rows[1].height == 480)
        #expect(saved.rows[2].height == nil)
    }

    @Test func formatVerticalMerge() {
        func cell() -> TableCell { TableCell(blocks: [.paragraph(Paragraph())]) }
        var table = Table(rows: (0..<4).map { _ in TableRow(cells: [cell(), cell()]) }, gridColumns: [1200, 1200], hasBorders: true)
        TableEditing.merge(in: &table, rows: 0...2, columns: 1...1)
        let middle = CellPosition(row: 1, column: 1)
        TableEditing.format(.margin3, in: &table, from: middle, to: middle)
        let margins: [Int?] = table.rows.map { $0.cells[1].margins?.top }
        #expect(margins == [60, 60, 60, nil])
        #expect(table.rows.allSatisfy { $0.cells[0].margins == nil })
    }

    @Test func formatCellRange() throws {
        let cell = "<w:tc><w:p/></w:tc>"
        let body = """
        <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="1200"/><w:gridCol w:w="1200"/><w:gridCol w:w="1200"/></w:tblGrid>
        <w:tr><w:tc><w:tcPr><w:gridSpan w:val="2"/><w:shd w:fill="123456"/><w:hideMark/></w:tcPr><w:p/></w:tc>\(cell)</w:tr>
        <w:tr>\(cell)\(cell)\(cell)</w:tr></w:tbl>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(var table)? = document.body.first else { Issue.record("Missing table"); return }
        for option in [TableEditing.CellFormat.alignBottom, .margin6, .borderDouble, .noWrap, .fitText] {
            TableEditing.format(option, in: &table, from: CellPosition(row: 1, column: 2), to: CellPosition(row: 0, column: 1))
        }
        document.body[0] = .table(table)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(let saved)? = reopened.body.first else { Issue.record("Missing saved table"); return }
        let merged = saved.rows[0].cells[0]
        #expect(merged.gridSpan == 2)
        #expect(merged.shadingHex == "123456")
        #expect(merged.preservedPropertiesXML?.contains("hideMark") == true)
        #expect(saved.rows[1].cells[0].verticalAlignment == nil)
        for cell in saved.rows[0].cells + saved.rows[1].cells.dropFirst() {
            #expect(cell.verticalAlignment == .bottom)
            #expect(cell.margins?.right == 120)
            #expect(cell.fitText && !cell.noWrap)
            #expect(cell.borders?.sides.values.compactMap { $0?.style } == Array(repeating: "double", count: 4))
        }
    }

    @Test func fitAndNoWrap() throws {
        let rows = ["<w:tcFitText/>", "<w:noWrap/>", #"<w:noWrap w:val="0"/><w:tcFitText w:val="off"/>"#].map { option in
            """
            <w:tr><w:tc><w:tcPr>\(option)</w:tcPr><w:p><w:r><w:t>Quarterly sales forecast for next year</w:t></w:r></w:p></w:tc></w:tr>
            """
        }
        let body = #"<w:tbl><w:tblPr><w:tblLayout w:type="fixed"/></w:tblPr><w:tblGrid><w:gridCol w:w="1800"/></w:tblGrid>"# + rows.joined() + "</w:tbl>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .table(let table)? = reopened.body.first else {
            Issue.record("Missing table")
            return
        }
        #expect(table.rows.map { $0.cells[0].fitText } == [true, false, false])
        #expect(table.rows.map { $0.cells[0].noWrap } == [false, true, false])
        let context = RenderContext(document: reopened, scheme: .light, images: ImageStore())
        let heights = TableRenderer.rowImages(table, context: context).map { $0.image.size.height }
        #expect(heights[0] == heights[1])
        #expect(heights[2] > heights[0] + 8)
    }

    @Test func patternedShading() throws {
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: """
            <w:p><w:pPr><w:shd w:val="pct20" w:color="FF0000" w:fill="FFFFFF"/></w:pPr><w:r><w:t>Gray</w:t></w:r></w:p>
            <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="5000"/></w:tblGrid><w:tr>
            <w:tc><w:tcPr><w:shd w:val="vertStripe" w:color="0000FF"/></w:tcPr><w:p><w:r><w:t>Cell</w:t></w:r></w:p></w:tc>
            </w:tr></w:tbl>
            """))
        let properties = try #require(document.allParagraphs.first?.properties)
        let pattern = try #require(properties.shadingPattern)
        #expect(pattern.cells.filter { $0 == "1" }.count == 13)
        #expect(properties.merged(with: ParagraphProperties()).shadingPattern == pattern)
        #expect(properties.merged(with: ParagraphProperties(shadingHex: "FFCCCC")).shadingPattern == nil)
        guard case .table(let table) = document.body[1] else {
            Issue.record("Expected a table")
            return
        }
        let appearance = TableStyling.appearances(of: table, styles: document.styles)[0][0]
        #expect(appearance.shadingPattern?.cells == String(repeating: "11001100", count: 8))
        #expect(appearance.shadingPattern?.foregroundHex == "0000FF")
        #expect(appearance.shadingPattern?.backgroundHex == "FFFFFF")
        let inherited = TableCondition(fillHex: "FFCCCC", shadingPattern: pattern)
        #expect(inherited.merged(with: TableCondition()).shadingPattern == pattern)
        #expect(inherited.merged(with: TableCondition(fillHex: "FFFFFF")).shadingPattern == nil)
        let image = try #require(PrintedPages(document: document).image(0, scale: 2))
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var red = 0, blue = 0
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 1] < 80 {
            if pixels[i] > 190 { red += 1 }
            if pixels[i + 2] > 190 { blue += 1 }
        }
        #expect(red > 100)
        #expect(blue > 100)
    }

    private func styles() -> StyleSheet {
        var sheet = StyleSheet()
        var style = StyleSheet.Style(id: "Banded", name: "Banded", kind: .table)
        style.tableConditions = [
            .wholeTable: TableCondition(fillHex: "FFFFFF"),
            .firstRow: TableCondition(runStyle: RunStyle(isBold: true, colorHex: "FFFFFF"), fillHex: "4472C4"),
            .band1Horz: TableCondition(fillHex: "D9E2F3"),
            .firstCol: TableCondition(runStyle: RunStyle(isItalic: true)),
        ]
        sheet.styles["Banded"] = style
        return sheet
    }

    private func table(rows: Int, look: TableLook) -> Table {
        var table = Table(
            rows: (0..<rows).map { _ in
                TableRow(cells: [TableCell(blocks: []), TableCell(blocks: [])])
            },
            gridColumns: [1000, 1000], styleID: "Banded", hasBorders: true
        )
        table.look = look
        return table
    }

    @Test("The header row, the bands and the first column each get their own look")
    func conditions() {
        var cells = table(rows: 4, look: TableLook())
        cells.rows[3].cells[1].shadingHex = "FF0000"
        let appearances = TableStyling.appearances(of: cells, styles: styles())
        #expect(appearances[0][1].fillHex == "4472C4")
        #expect(appearances[0][1].condition.runStyle.isBold == true)
        // Bands start after the header row: rows 1 and 3 are the first band.
        #expect(appearances[1][1].fillHex == "D9E2F3")
        #expect(appearances[2][1].fillHex == "FFFFFF")
        // The header row wins over the first column, but keeps its italics.
        #expect(appearances[0][0].condition.runStyle.isItalic == true)
        #expect(appearances[0][0].fillHex == "4472C4")
        // A cell's own shading beats its style's.
        #expect(appearances[3][1].fillHex == "FF0000")
    }

    @Test("A table can turn its style's header row and bands off")
    func look() {
        let plain = TableLook(firstRow: false, firstColumn: false, bandedRows: false)
        let appearances = TableStyling.appearances(of: table(rows: 3, look: plain), styles: styles())
        #expect(appearances.flatMap { $0 }.allSatisfy { $0.fillHex == "FFFFFF" })
    }

    @Test("tblLook reads as hex flags and as attributes")
    func lookFlags() throws {
        let hex = try XMLLite.parse(Data("<tblLook val=\"04A0\"/>".utf8))
        let flags = PropertyReader.tableLook(hex)
        #expect(flags.firstRow && flags.firstColumn && flags.bandedRows && !flags.bandedColumns && !flags.lastRow)
        let attributes = try XMLLite.parse(Data("<tblLook firstRow=\"0\" noHBand=\"1\"/>".utf8))
        let named = PropertyReader.tableLook(attributes)
        #expect(!named.firstRow && !named.bandedRows)
    }

    @Test("A table's alignment, indent and row heights are read, drawn and kept on save")
    func placementAndRowHeights() throws {
        func table(_ properties: String, _ rows: String) -> String {
            "<w:tbl><w:tblPr>\(properties)</w:tblPr><w:tblGrid><w:gridCol w:w=\"2000\"/></w:tblGrid>\(rows)</w:tbl>"
        }
        let row = { (properties: String) in "<w:tr>\(properties)<w:tc><w:p><w:r><w:t>Cell</w:t></w:r></w:p></w:tc></w:tr>" }
        let body = table("<w:jc w:val=\"center\"/>", row("<w:trPr><w:trHeight w:val=\"1440\"/></w:trPr>"))
            + table("<w:tblInd w:w=\"720\" w:type=\"dxa\"/>", row("<w:trPr><w:trHeight w:val=\"200\" w:hRule=\"exact\"/></w:trPr>"))
            + "<w:p/><w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/></w:sectPr>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let tables = document.body.compactMap { block -> Table? in if case .table(let table) = block { return table } else { return nil } }
        #expect(tables.count == 2)
        #expect(tables[0].alignment == .center && tables[0].rows[0].height == 1440 && !tables[0].rows[0].isHeightExact)
        #expect(tables[1].indent == 720 && tables[1].rows[0].height == 200 && tables[1].rows[0].isHeightExact)

        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        #expect(TableRenderer.rowImages(tables[0], context: context)[0].image.size.height >= 72)
        #expect(TableRenderer.rowImages(tables[1], context: context)[0].image.size.height <= 11)
        #expect(DocumentRenderer.blockParagraphStyle(for: .table(tables[0])).alignment == .center)
        #expect(DocumentRenderer.blockParagraphStyle(for: .table(tables[1])).headIndent == 36)

        let xml = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(xml.contains("w:hRule=\"exact\"") && xml.contains("<w:jc w:val=\"center\"/>"))
    }
}
