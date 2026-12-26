import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

/// Edits followed by a save and a read, for what they must leave as it was.
@MainActor
@Suite("What edits leave alone")
struct EditKeepingTests {
    private func reopened(_ document: WordDocument) throws -> WordDocument {
        try DOCXReader.document(from: DOCXWriter.data(from: document))
    }

    private func table(in document: WordDocument?) throws -> Table {
        try #require(document?.body.lazy.compactMap { if case .table(let table) = $0 { table } else { nil } }.first)
    }

    private func makeController(_ document: WordDocument) -> (DocumentTextController, () -> WordDocument?) {
        let controller = DocumentTextController(document: document, scheme: .light)
        let state = EditorState()
        controller.state = state
        state.controller = controller
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        return (controller, { latest ?? state.controller?.document })
    }

    private func type(_ text: String, into textView: UITextView) {
        for character in text {
            let range = textView.selectedRange
            if textView.delegate?.textView?(textView, shouldChangeTextIn: range, replacementText: String(character)) ?? true {
                textView.insertText(String(character))
            }
        }
    }

    // MARK: - Tables

    /// One cell holding formatted text, a link and a table of its own.
    private static let richCell = """
        <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="6000"/></w:tblGrid><w:tr><w:tc><w:tcPr><w:tcW w:w="6000" w:type="dxa"/></w:tcPr>\
        <w:p><w:r><w:t xml:space="preserve">See </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">bold </w:t></w:r>\
        <w:hyperlink r:id="rIdLink"><w:r><w:t>the site</w:t></w:r></w:hyperlink></w:p>\
        <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="2000"/></w:tblGrid><w:tr><w:tc><w:p><w:r><w:t>Inner</w:t></w:r></w:p></w:tc></w:tr></w:tbl>\
        <w:p><w:r><w:t>End</w:t></w:r></w:p></w:tc></w:tr></w:tbl><w:p/>
        """

    private func expectRichCell(_ cell: TableCell, text: String) {
        #expect(cell.plainText == text)
        let inlines = cell.blocks.flatMap(\.paragraphs).flatMap(\.inlines)
        #expect(inlines.contains { $0.plainText.contains("bold") && $0.format.style.isBold == true })
        #expect(inlines.contains { $0.hyperlink?.url?.host() == "example.com" })
        #expect(cell.blocks.contains { if case .table = $0 { true } else { false } })
    }

    @Test("Changing a cell's text in the table panel keeps its formatting, link and nested table")
    func cellTextInPanel() throws {
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: Self.richCell))
        var table = try table(in: document)
        let text = table.rows[0].cells[0].plainText
        let retitled = text.replacingOccurrences(of: "See", with: "Read")
        let changed = retitled.replacingOccurrences(of: "Inner", with: "Within")
        for text in [retitled, changed] {
            #expect(TableEditing.setText(text, row: 0, cell: 0, in: &table))
        }
        let allAtOnce = changed.replacingOccurrences(of: "Read", with: "Open")
            .replacingOccurrences(of: "Within", with: "Inside")
            .replacingOccurrences(of: "End", with: "Done")
        #expect(TableEditing.setText(allAtOnce, row: 0, cell: 0, in: &table))
        let kept = table
        #expect(!TableEditing.setText("Replaced", row: 0, cell: 0, in: &table))
        #expect(!TableEditing.setText(allAtOnce.replacingOccurrences(of: "\nInside", with: "Inside"), row: 0, cell: 0, in: &table))
        #expect(table == kept)
        document.body[0] = .table(table)
        expectRichCell(try self.table(in: reopened(document)).rows[0].cells[0], text: allAtOnce)
    }

    @Test("Editing a cell on the page keeps its nested table, and leaving it unedited changes nothing")
    func cellOnPage() throws {
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: Self.richCell))
        let (controller, latest) = makeController(document)
        let original = try table(in: document)
        controller.beginCellEditing(table: original, at: CellPosition(row: 0, column: 0))
        controller.endCellEditing()
        #expect(try table(in: latest()) == original)

        controller.beginCellEditing(table: original, at: CellPosition(row: 0, column: 0))
        let editor = try #require(controller.cellSession?.editor)
        editor.selectedRange = NSRange(location: 0, length: 0)
        type("Now ", into: editor)
        controller.endCellEditing()
        let saved = try table(in: reopened(#require(latest())))
        expectRichCell(saved.rows[0].cells[0], text: "Now " + original.rows[0].cells[0].plainText)
    }

    @Test("Text typed in a cell stays when the page is drawn again in dark mode")
    func cellThroughSchemeChange() throws {
        let (controller, latest) = makeController(WordDocument())
        controller.insertTable(rows: 1, columns: 1)
        controller.beginCellEditing(table: try table(in: latest()), at: CellPosition(row: 0, column: 0))
        type("Typed", into: try #require(controller.cellSession?.editor))
        controller.update(document: controller.document, scheme: .dark)
        #expect(controller.cellSession?.editor.text == "Typed")
        controller.flush()
        #expect(try table(in: latest()).rows[0].cells[0].plainText == "Typed")
    }

    @Test("While tracking, typing in a cell is an insertion")
    func trackingInCell() throws {
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: Self.richCell))
        document.trackRevisions = true
        let (controller, latest) = makeController(document)
        controller.beginCellEditing(table: try table(in: document), at: CellPosition(row: 0, column: 0))
        let editor = try #require(controller.cellSession?.editor)
        editor.selectedRange = NSRange(location: 0, length: 0)
        type("New", into: editor)
        controller.endCellEditing()
        let cell = try table(in: reopened(#require(latest()))).rows[0].cells[0]
        let inserted = cell.blocks.flatMap(\.paragraphs).flatMap(\.inlines).filter { $0.revision?.kind == .insertion }
        #expect(inserted.map(\.plainText).joined() == "New")
    }

    // MARK: - Sections

    private static func columns(_ xml: String) -> String {
        "<w:p><w:r><w:t>Text</w:t></w:r></w:p><w:sectPr><w:pgSz w:w=\"12240\" w:h=\"15840\"/>\(xml)</w:sectPr>"
    }

    @Test("Changing the column count of a section with columns of their own widths is saved")
    func columnCount() throws {
        var parts = Fixtures.parts(body: Self.columns(""))
        var xml = Fixtures.text(parts, "word/document.xml")
        let uneven = "<w:cols w:num=\"2\" w:equalWidth=\"0\"><w:col w:w=\"3000\" w:space=\"720\"/><w:col w:w=\"5640\"/></w:cols>"
        let start = try #require(xml.range(of: "<w:cols ", options: .backwards))
        let end = try #require(xml.range(of: "/>", range: start.lowerBound..<xml.endIndex))
        xml.replaceSubrange(start.lowerBound..<end.upperBound, with: uneven)
        parts["word/document.xml"] = Data(xml.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        try #require(document.pageSetup.columnSizes.count == 2)
        #expect(try reopened(document).pageSetup.columnSizes.count == 2)
        document.pageSetup.columns = 3
        let saved = try reopened(document)
        #expect(saved.pageSetup.columns == 3)
        #expect(saved.pageSetup.columnSizes.isEmpty)
    }

    @Test("What is typed into a new header goes in with the header itself")
    func newHeader() throws {
        let (controller, latest) = makeController(WordDocument())
        var text = HeaderFooterText(text: "H", isFooter: false)
        text.isEdited = true
        controller.updateSection(adding: ["rIdNew": text]) { $0.headerFooters.headers[.default] = "rIdNew" }
        let document = try #require(latest())
        #expect(document.headerFooters["rIdNew"]?.text == "H")
        #expect(document.pageSetup.headerFooters.headers[.default] == "rIdNew")
        let saved = try reopened(document)
        let id = try #require(saved.pageSetup.headerFooters.headers[.default])
        #expect(saved.headerFooters[id]?.text == "H")
    }

    // MARK: - Drawings, revisions and text

    @Test("A fill and a line picked for a shape already in the file are saved, and its text kept")
    func shapeColors() throws {
        let properties = "<a:solidFill><a:srgbClr val=\"FF0000\"/></a:solidFill><a:ln w=\"12700\"><a:solidFill><a:srgbClr val=\"0000FF\"/></a:solidFill></a:ln>"
        var document = try ShapeTests.document(body: ShapeTests.anchored(ShapeTests.shape(properties: properties, text: "Label")) + ShapeTests.paragraph("After"))
        guard case .paragraph(var paragraph) = document.body[0] else {
            Issue.record("not the block expected")
            return
        }
        let index = try #require(paragraph.inlines.firstIndex { if case .image = $0.content { true } else { false } })
        guard case .image(var image) = paragraph.inlines[index].content, case .shape(var shape)? = image.object else {
            Issue.record("the shape went missing")
            return
        }
        shape.fillHex = "00FF00"
        shape.lineHex = "123456"
        image.object = .shape(shape)
        image.isEdited = true
        paragraph.inlines[index].content = .image(image)
        document.body[0] = .paragraph(paragraph)
        let saved = try ShapeTests.shapeSpec(reopened(document))
        #expect(saved.fillHex == "00FF00")
        #expect(saved.lineHex == "123456")
        #expect(saved.text == "Label")
    }

    @Test("Text one reviewer inserted and another deleted keeps both marks")
    func insertedThenDeleted() throws {
        let body = """
            <w:p><w:r><w:t xml:space="preserve">Kept </w:t></w:r><w:ins w:id="1" w:author="Ana" w:date="2024-01-01T00:00:00Z">\
            <w:del w:id="2" w:author="Ben" w:date="2024-01-02T00:00:00Z"><w:r><w:delText>gone</w:delText></w:r></w:del></w:ins></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .paragraph(var paragraph) = document.body[0] else {
            Issue.record("not the block expected")
            return
        }
        paragraph.inlines[0].content = .text("Changed ")
        document.body[0] = .paragraph(paragraph)
        let xml = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(xml.contains("Changed "))
        #expect(xml.contains("w:author=\"Ana\""))
        #expect(xml.contains("w:author=\"Ben\""))
        #expect(try reopened(document).allParagraphs.first?.plainText == document.allParagraphs.first?.plainText)
    }

    @Test("Size can be stepped past 96 points")
    func largeSizes() throws {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: "Big"))]
        let (controller, latest) = makeController(document)
        controller.textView.selectedRange = NSRange(location: 0, length: 3)
        controller.adjustFontSize(by: 100)
        controller.adjustFontSize(by: 1)
        let edited = try #require(latest())
        let size = try #require(reopened(edited).allParagraphs.first?.inlines.first?.format.style.fontSize)
        #expect(size > 192)
    }

    @Test("A font size that isn't a number is read as a size or left out, and the document opens", arguments: ["24.5", "", "abc", "1e400", "99999999999999999999"])
    func oddFontSize(value: String) throws {
        let body = "<w:p><w:r><w:rPr><w:sz w:val=\"\(value)\"/></w:rPr><w:t>Text</w:t></w:r></w:p>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        #expect(try reopened(document).allParagraphs.first?.plainText == "Text")
    }

    // MARK: - Markdown

    @Test("Headings of every level survive editing as rich text", arguments: 1...6)
    func headingLevels(level: Int) {
        let marks = String(repeating: "#", count: level)
        let text = "\(marks) Heading\n\nText\n"
        let (rich, kept) = MarkdownEditing.richText(from: MarkdownEditing.source(text: text, like: WordDocument()))
        var edited = rich
        guard case .paragraph(var paragraph)? = edited.body.last(where: { !$0.paragraphs.allSatisfy(\.plainText.isEmpty) }),
              let index = edited.body.firstIndex(where: { $0.id == paragraph.id }) else {
            Issue.record("the text went missing")
            return
        }
        paragraph.inlines[0].content = .text("Changed")
        edited.body[index] = .paragraph(paragraph)
        let written = PlainText.text(of: MarkdownEditing.source(from: edited, kept: kept))
        #expect(written.hasPrefix("\(marks) Heading\n"))
        #expect(written.contains("Changed"))
    }

    @Test("A link whose text is an address, and a link definition in code, show as written")
    func previewLinks() {
        let link = MarkdownHTML.body(from: "[https://example.com/a](https://example.org/b)")
        #expect(link.contains("href=\"https://example.org/b\""))
        #expect(!link.contains("href=\"https://example.com/a\""))
        #expect(link.contains(">https://example.com/a</a>"))
        let code = MarkdownHTML.body(from: "```\n[name]: https://example.com\n```\n")
        #expect(code.contains("[name]: https://example.com"))
    }

    // MARK: - Pages

    @Test("Text on either side of a table deleted from a Pages paragraph stays apart")
    func pagesTableDeletion() throws {
        func texts(_ document: WordDocument) -> [String] {
            document.body.compactMap { if case .paragraph(let paragraph) = $0 { paragraph.plainText } else { nil } }
        }
        var document = try PagesReader.document(from: PagesWriterTests.data("Fields.pages"))
        let index = try #require(document.body.firstIndex { if case .table = $0 { true } else { false } })
        // One paragraph, with the table set in the middle of it.
        document.pagesSource?.body?.continuations.formUnion([document.body[index].id, document.body[index + 1].id])
        document = try PagesReader.document(from: PagesWriter.data(for: document))
        let expected = texts(document)
        let continuations = try #require(document.pagesSource?.body?.continuations)
        try #require(continuations.contains(document.body[index].id) && continuations.contains(document.body[index + 1].id))

        document.body.remove(at: index)
        #expect(try texts(PagesReader.document(from: PagesWriter.data(for: document))) == expected)
    }

    // MARK: - Damaged packages

    @Test("A package cut short or with sizes past its end is reported, not a crash")
    func damagedPackage() throws {
        let whole = [UInt8](try DOCXWriter.data(from: WordDocument()))
        for length in stride(from: 0, to: whole.count, by: max(1, whole.count / 60)) {
            _ = try? ZipArchive.entries(in: Data(whole.prefix(length)))
        }
        let directory = try #require(whole.indices.dropLast(3).first { Array(whole[$0..<$0 + 4]) == [0x50, 0x4B, 1, 2] })
        for field in [20, 24, 28, 42] {
            var damaged = whole
            for byte in 0..<(field == 28 ? 2 : 4) { damaged[directory + field + byte] = 0xFF }
            #expect(throws: (any Error).self) { try ZipArchive.entries(in: Data(damaged)) }
        }
    }

    // MARK: - Equations

    @Test("An equation keeps all of what was typed", arguments: ["f(x)=1", "sin^2 x+cos^2 x=1", "a) b", "x+", "lim_(n->0) 1/n"])
    func equation(text: String) {
        let xml = LinearMath.omml(text)
        let first = LinearMath.linear(fromXML: xml)
        let letters = { (string: String) in string.filter { $0.isLetter || $0.isNumber } }
        #expect(letters(first) == letters(text))
        #expect(LinearMath.linear(fromXML: LinearMath.omml(first)) == first)
    }
}
