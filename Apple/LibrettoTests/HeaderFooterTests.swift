import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("Headers and footers")
struct HeaderFooterTests {
    @Test("An edited header is written over its part, its page number a field")
    func editsHeader() throws {
        var document = try Fixtures.document()
        let id = try #require(document.pageSetup.headerFooters.headers[.default])
        document.headerFooters[id]?.text = "Draft\tPage {PAGE} of {NUMPAGES}"
        document.headerFooters[id]?.alignment = .center
        document.headerFooters[id]?.isEdited = true

        let parts = try Fixtures.written(document)
        let header = Fixtures.text(parts, "word/header1.xml")
        #expect(header.contains("<w:jc w:val=\"center\"/>"))
        #expect(header.contains("<w:fldSimple w:instr=\" PAGE \">"))
        #expect(header.contains("<w:fldSimple w:instr=\" NUMPAGES \">"))
        #expect(header.contains("<w:tab/>"))
        #expect(!header.contains(">7<"))
        let reread = try DOCXReader.document(fromParts: parts)
        #expect(reread.header?.resolved(page: 2, of: 5) == "Draft\tPage 2 of 5")
        #expect(reread.header?.alignment == .center)
    }

    @Test("Page numbers keep the section's format, read and written as w:pgNumType")
    func pageNumberFormat() throws {
        var document = try Fixtures.document()
        document.pageSetup.pageNumberFormat = "upperRoman"
        let parts = try Fixtures.written(document)
        #expect(Fixtures.text(parts, "word/document.xml").contains("<w:pgNumType w:fmt=\"upperRoman\"/>"))

        var reread = try DOCXReader.document(fromParts: parts)
        #expect(reread.pageSetup.pageNumberFormat == "upperRoman")
        let texts = WordDocumentHeaderFooter(document: reread)
        #expect(texts.section(forPage: 3).pageNumberFormat == "upperRoman")
        #expect(texts.header(forPage: 3)?.resolved(page: 4, of: 9, format: "upperRoman") == "Page IV")

        reread.pageSetup.pageNumberFormat = nil
        #expect(!Fixtures.text(try Fixtures.written(reread), "word/document.xml").contains("pgNumType"))
    }

    @Test("A section numbering its pages by chapter leads them with the chapter heading's number")
    func chapterPageNumbers() throws {
        var parts = Fixtures.parts(body: Fixtures.body)
        let main = Fixtures.text(parts, "word/document.xml").replacingOccurrences(
            of: "<w:cols w:space=\"720\"/>", with: "<w:pgNumType w:chapStyle=\"1\" w:chapSep=\"enDash\"/><w:cols w:space=\"720\"/>"
        )
        parts["word/document.xml"] = Data(main.utf8)
        let document = try DOCXReader.document(fromParts: parts)
        #expect(document.pageSetup.chapterNumbering == PageSetup.ChapterNumbering(headingLevel: 1, separator: "\u{2013}"))

        var texts = WordDocumentHeaderFooter(document: document)
        texts.pageChapters = [1: "2"]
        #expect(texts.chapterPrefix(forPage: 0) == nil)
        #expect(texts.chapterPrefix(forPage: 1) == "2\u{2013}")
        #expect(texts.header(forPage: 1).map {
            $0.resolved(page: 3, of: 5, chapter: texts.chapterPrefix(forPage: 1))
        } == "Page 2\u{2013}3")
        #expect(Fixtures.text(try Fixtures.written(document), "word/document.xml").contains("w:chapStyle=\"1\""))
    }

    @Test("Each page takes the number of the last chapter heading on or before it")
    func chapterOfEachPage() throws {
        let heading = { (text: String) in
            "<w:p><w:pPr><w:pStyle w:val=\"Heading1\"/><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr><w:r><w:t>\(text)</w:t></w:r></w:p>"
        }
        let pageBreak = "<w:p><w:r><w:t>Text</w:t></w:r><w:r><w:br w:type=\"page\"/></w:r></w:p>"
        var parts = Fixtures.parts(body: heading("Intro") + pageBreak + pageBreak + heading("Methods") + "<w:p><w:r><w:t>End</w:t></w:r></w:p>")
        parts["word/header1.xml"] = Data("""
            <w:hdr xmlns:w="\(OOXML.wordNamespace)"><w:p><w:fldSimple w:instr="STYLEREF Heading1"><w:r><w:t>old</w:t></w:r></w:fldSimple></w:p></w:hdr>
            """.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        document.pageSetup.chapterNumbering = PageSetup.ChapterNumbering(headingLevel: 1)
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let storage = NSTextStorage(
            attributedString: DocumentRenderer.render(document.body, context: context, finalSection: document.pageSetup).string
        )
        let layout = PageLayoutManager(geometry: PageGeometry(setup: document.pageSetup, gap: 20))
        layout.styles = document.styles
        layout.sections = SectionLayout.spans(in: storage, final: document.pageSetup)
        let container = PageTextContainer()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let pages = layout.layOutPages(in: container, startingWith: 1)
        #expect(pages == 3)
        let texts = WordDocumentHeaderFooter(document: document, layout: layout, pages: pages)
        #expect((0..<3).map(texts.chapterPrefix(forPage:)) == ["1-", "1-", "2-"])
        #expect((0..<3).map { texts.styleText("Heading1", on: $0, last: false) } == ["Intro", "Intro", "Methods"])
        #expect(texts.header(forPage: 0)?.runningTemplate == "{STYLEREF_0}")
        #expect(texts.header(forPage: 0)?.text == "old")
    }

    @Test("A section that starts its page numbers over is numbered from its start")
    func pageNumberRestart() throws {
        let body = Fixtures.body.replacingOccurrences(
            of: "<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/></w:sectPr>",
            with: "<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgNumType w:fmt=\"lowerRoman\"/></w:sectPr>"
        )
        var parts = Fixtures.parts(body: body)
        let main = Fixtures.text(parts, "word/document.xml")
            .replacingOccurrences(of: "<w:cols w:space=\"720\"/>", with: "<w:pgNumType w:start=\"1\"/><w:cols w:space=\"720\"/>")
        parts["word/document.xml"] = Data(main.utf8)
        let document = try DOCXReader.document(fromParts: parts)
        #expect(document.pageSetup.pageNumberStart == 1)
        let front = try #require(document.body.compactMap { block -> PageSetup? in
            if case .paragraph(let paragraph) = block { return paragraph.section } else { return nil }
        }.first)
        #expect(front.pageNumberStart == nil)

        // Three pages of front matter, then the body starting over at 1.
        let texts = WordDocumentHeaderFooter(document: document, sections: [front, document.pageSetup], pageSections: [0, 0, 0, 1, 1])
        #expect((0..<5).map(texts.pageNumber(forPage:)) == [1, 2, 3, 1, 2])
        #expect(texts.pageNumbers(count: 5) == [1, 2, 3, 1, 2])
        #expect(texts.header(forPage: 3).map {
            $0.resolved(page: texts.pageNumber(forPage: 3), of: 5)
        } == "Page 1")
        #expect(texts.section(forPage: 2).pageNumberFormat == "lowerRoman")
        #expect(document.header.map {
            $0.resolved(page: texts.pageNumber(forPage: 2), of: 5, format: "lowerRoman")
        } == "Page iii")

        let rewritten = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(rewritten.contains("w:start=\"1\""))
    }

    @Test("Page borders are read with their lines, where they are measured from and which pages show them")
    func pageBorders() throws {
        let body = Fixtures.body.replacingOccurrences(
            of: "<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/></w:sectPr>",
            with: "<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgBorders w:offsetFrom=\"page\" w:display=\"notFirstPage\">"
                + "<w:top w:val=\"double\" w:sz=\"12\" w:space=\"24\" w:color=\"FF0000\"/><w:left w:val=\"single\" w:sz=\"8\" w:space=\"24\" w:color=\"auto\"/>"
                + "<w:bottom w:val=\"nil\"/></w:pgBorders></w:sectPr>"
        )
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let borders = try #require(document.allParagraphs.compactMap(\.section).first?.pageBorders)
        #expect(borders.fromPageEdge && borders.display == .notFirstPage)
        #expect(borders.lines[.top] == PageBorders.Line(style: "double", width: 1.5, colorHex: "FF0000", space: 24))
        #expect(borders.lines[.left]?.colorHex == nil && borders.lines[.bottom] == nil)
        let texts = WordDocumentHeaderFooter(document: document, sections: [borders].map { var setup = PageSetup(); setup.pageBorders = $0; return setup }, pageSections: [0, 0])
        #expect(texts.pageBorders(forPage: 0) == nil)
        #expect(texts.pageBorders(forPage: 1) == borders)
    }

    @Test("Lines are numbered every so many, from the section's start, leaving out paragraphs that suppress them")
    @MainActor
    func lineNumbers() throws {
        let paragraphs = (1...6).map { "<w:p><w:r><w:t>Line \($0)</w:t></w:r></w:p>" }.joined()
            + "<w:p><w:pPr><w:suppressLineNumbers/></w:pPr><w:r><w:t>Not counted</w:t></w:r></w:p>"
            + "<w:p><w:r><w:t>Line 7</w:t></w:r></w:p>"
        var parts = Fixtures.parts(body: paragraphs)
        parts["word/document.xml"] = Data(Fixtures.text(parts, "word/document.xml").replacingOccurrences(
            of: "<w:cols w:space=\"720\"/>",
            with: "<w:lnNumType w:countBy=\"2\" w:start=\"9\" w:restart=\"continuous\" w:distance=\"360\"/><w:cols w:space=\"720\"/>"
        ).utf8)
        let document = try DOCXReader.document(fromParts: parts)
        #expect(document.pageSetup.lineNumbering == LineNumbering(countBy: 2, start: 10, restart: .continuous, distance: 18))
        let controller = DocumentTextController(document: document, scheme: .light)
        let marks = controller.layoutManager.lineNumberMarks()[0] ?? []
        // Lines numbered 10 to 16, the suppressed one skipped; every second number shows.
        #expect(marks.map(\.number) == [10, 12, 14, 16])
        #expect(marks.allSatisfy { $0.distance == 18 })
        #expect(zip(marks, marks.dropFirst()).allSatisfy { $0.y < $1.y })
    }

    @Test("A start set in page setup is saved, changed and taken off again")
    func pageNumberStartSaved() throws {
        var document = try Fixtures.document()
        document.pageSetup.pageNumberStart = 4
        var reread = try DOCXReader.document(fromParts: try Fixtures.written(document))
        #expect(reread.pageSetup.pageNumberStart == 4)
        reread.pageSetup.pageNumberStart = 0
        reread = try DOCXReader.document(fromParts: try Fixtures.written(reread))
        #expect(reread.pageSetup.pageNumberStart == 0)
        reread.pageSetup.pageNumberStart = nil
        #expect(!Fixtures.text(try Fixtures.written(reread), "word/document.xml").contains("pgNumType"))
    }

    @Test("A first section with a start of its own numbers its first page from it")
    func firstSectionStart() {
        var setup = PageSetup()
        setup.pageNumberStart = 5
        let texts = WordDocumentHeaderFooter(document: WordDocument(), sections: [setup], pageSections: [0, 0])
        #expect(texts.pageNumber(forPage: 0) == 5)
        #expect(texts.pageNumber(forPage: 1) == 6)
    }

    @Test("A first-page footer gets a part, a relationship and a reference of its own")
    func addsFirstPageFooter() throws {
        var document = try Fixtures.document()
        let id = document.unusedHeaderFooterID(isFooter: true)
        document.headerFooters[id] = HeaderFooterText(text: "Confidential", isFooter: true, isEdited: true)
        document.pageSetup.headerFooters.footers[.first] = id
        document.pageSetup.headerFooters.titlePage = true

        let parts = try Fixtures.written(document)
        #expect(Fixtures.text(parts, "word/footer1.xml").contains("<w:ftr"))
        #expect(Fixtures.text(parts, "word/_rels/document.xml.rels").contains("Target=\"footer1.xml\""))
        #expect(Fixtures.text(parts, "[Content_Types].xml").contains("/word/footer1.xml"))
        let xml = Fixtures.text(parts, "word/document.xml")
        #expect(xml.contains("<w:footerReference r:id=\"\(id)\" w:type=\"first\"/>"))
        #expect(xml.contains("<w:titlePg/>"))
        // The header the section had is still referred to.
        #expect(xml.contains("<w:headerReference r:id=\"rIdHeader\" w:type=\"default\"/>"))

        let reread = try DOCXReader.document(fromParts: parts)
        let texts = WordDocumentHeaderFooter(document: reread)
        #expect(texts.footer(forPage: 0)?.text == "Confidential")
        #expect(texts.footer(forPage: 1) == nil)
        // The first page has its own header, which it has not been given.
        #expect(texts.header(forPage: 0) == nil)
        #expect(texts.header(forPage: 1)?.resolved(page: 2, of: 2) == "Page 2")
    }

    @Test("Odd and even headers are a setting of the whole document")
    func evenAndOdd() throws {
        var document = try Fixtures.document()
        document.evenAndOddHeaders = true
        let parts = try Fixtures.written(document)
        #expect(Fixtures.text(parts, "word/settings.xml").contains("<w:evenAndOddHeaders/>"))
        let reread = try DOCXReader.document(fromParts: parts)
        #expect(reread.evenAndOddHeaders)
        // Even pages have no header of their own yet.
        #expect(WordDocumentHeaderFooter(document: reread).header(forPage: 1) == nil)
        #expect(WordDocumentHeaderFooter(document: reread).header(forPage: 2) != nil)
    }
}
