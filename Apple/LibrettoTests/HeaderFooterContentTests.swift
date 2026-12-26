import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("Header and footer content")
struct HeaderFooterContentTests {
    private func document() throws -> WordDocument {
        try DOCXReader.document(from: Data(contentsOf: RenderingTests.folder.appending(path: "header.docx")))
    }

    @Test("Positional tabs follow the header width without changing the stored XML")
    func positionalTabs() throws {
        let xml = #"<w:ptab xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" w:alignment="center" w:relativeTo="indent"/>"#
        var paragraph = Paragraph()
        paragraph.properties.indentLeft = 720
        paragraph.inlines = [Inline(.runChild(xml: xml, display: nil)), Inline(.text("Heading"))]
        let result = HeaderFooterReader.resolved([.paragraph(paragraph)], environment: FieldEnvironment(), width: 468)
        guard case .paragraph(let header)? = result.first else { Issue.record("Missing header"); return }
        #expect(header.properties.tabStops == [TabStop(position: 5040, alignment: .center)])
        #expect(header.inlines.first?.content == .tab)
        #expect(paragraph.inlines.first?.content == .runChild(xml: xml, display: nil))
    }

    @Test("Section page fields count only the pages in their section")
    func sectionPages() throws {
        var layout = WordDocumentHeaderFooter()
        layout.sections = [.init(), .init()]
        layout.pageSections = [0, 0, 1, 1, 1]
        var environment = FieldEnvironment(pageCount: 5)
        environment.sectionPageCount = layout.sectionPageCount(forPage: 2, total: 5)
        var sequences: [String: Int] = [:]
        func field(_ name: String) -> String? {
            Fields.result(of: [name], paragraph: Paragraph(), environment: environment, bookmarks: [:], sequences: &sequences)
        }
        #expect(field("SECTIONPAGES") == "3")
        #expect(field("NUMPAGES") == "5")
        #expect(layout.sectionPageCount(forPage: 1, total: 5) == 2)
    }

    @Test("Editing a header run and a footer cell preserves artwork and live fields")
    func editRuns() throws {
        var document = try document()
        let title = try #require(document.marginFields.first { $0.value == "Quarterly Report" })
        let cell = try #require(document.marginFields.first { $0.value == "Confidential" })
        #expect(!document.marginFields.contains { $0.value == "1" })
        func edit(_ id: String, _ value: String) -> Bool { document.editInspectorField(id, value: value) }
        #expect(!edit(title.id, "Invalid\nline"))
        #expect(edit(title.id, ""))
        #expect(edit(title.id, " Q1 & Q2 "))
        #expect(edit(cell.id, "Internal"))
        let id = try #require(document.pageSetup.headerFooters.headers[.default])
        document.alignMargin(id, to: .center)
        document.appendMarginNumber(id, total: false)
        let saved = try DOCXWriter.data(from: document)
        let reopened = try DOCXReader.document(from: saved)
        let header = try #require(reopened.header)
        #expect(header.watermark?.text == "DRAFT")
        #expect(header.alignment == .center)
        #expect(header.resolved(page: 4, of: 7).hasSuffix(" Q1 & Q2 4"))
        guard case .paragraph(let paragraph)? = header.blocks.first else {
            Issue.record("Missing header paragraph")
            return
        }
        #expect(paragraph.inlines.contains { $0.plainText == " Q1 & Q2 " && $0.format.style.isBold == true })
        #expect(paragraph.inlines.contains { if case .image = $0.content { return true } else { return false } })
        let footer = try #require(reopened.footer)
        #expect(footer.blocks.contains { if case .table = $0 { return true } else { return false } })
        #expect(footer.resolved(page: 4, of: 7).contains("InternalPage 4 of 7"))
    }

    @Test("A header is read with its formatting, its picture and its watermark")
    func readsContent() throws {
        let document = try document()
        let id = try #require(document.pageSetup.headerFooters.headers[.default])
        let header = try #require(document.headerFooters[id])
        #expect(header.partPath == "word/header1.xml")
        #expect(header.watermark?.text == "DRAFT")
        #expect(header.watermark?.rotation == 315)
        guard case .paragraph(let paragraph)? = header.blocks.first else {
            Issue.record("No paragraph")
            return
        }
        #expect(paragraph.inlines.contains { if case .image = $0.content { return true } else { return false } })
        #expect(paragraph.inlines.contains { $0.plainText == "Quarterly Report" && $0.format.style.isBold == true })
        let package = document.package.seen(fromPartAt: "word/header1.xml")
        #expect(package.data(forRelationship: "rIdLogo") != nil)
        #expect(document.package.data(forRelationship: "rIdLogo") == nil)
    }

    @Test("A footer's table is kept, and it is shown though a header holds only a picture")
    func keepsTables() throws {
        let document = try document()
        let id = try #require(document.pageSetup.headerFooters.footers[.default])
        let footer = try #require(document.headerFooters[id])
        #expect(footer.blocks.contains { if case .table = $0 { return true } else { return false } })
        var picture = HeaderFooterText(text: "", hasRichContent: true)
        picture.blocks = [.paragraph(Paragraph())]
        #expect(!picture.isBlank)
        #expect(HeaderFooterText(text: " ").isBlank)
    }

    @Test("Once its text is changed, a header is drawn as that text will be written")
    func drawsEditedText() throws {
        var document = try document()
        let id = try #require(document.pageSetup.headerFooters.headers[.default])
        document.headerFooters[id]?.text = "Changed {PAGE}"
        document.headerFooters[id]?.isEdited = true
        let blocks = HeaderFooterReader.blocks(of: try #require(document.headerFooters[id]), styles: document.styles)
        #expect(blocks.count == 1)
        guard case .paragraph(let paragraph)? = blocks.first else {
            Issue.record("not the block expected")
            return
        }
        #expect(paragraph.plainText.hasPrefix("Changed "))
    }

    @Test("Each page's header and footer are drawn, with the page's number")
    @MainActor
    func drawsOnThePage() throws {
        let document = try document()
        let pages = PrintedPages(document: document)
        let image = try #require(pages.image(0, scale: 1))
        // The logo's dark blue, in the top margin where the header is.
        let data = try #require(image.dataProvider?.data as Data?)
        let row = 46, column = 80
        let offset = row * image.bytesPerRow + column * image.bitsPerPixel / 8
        let pixel = [data[offset], data[offset + 1], data[offset + 2]]
        #expect(pixel.contains { $0 < 120 })
    }
}
