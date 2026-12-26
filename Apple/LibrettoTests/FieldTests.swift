import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@MainActor
@Suite("Updating and inserting fields")
struct FieldUpdateTests {
    private func makeController(_ texts: [String]) -> (DocumentTextController, () -> WordDocument?) {
        var document = WordDocument()
        document.body = texts.map { .paragraph(Paragraph(text: $0)) }
        let controller = DocumentTextController(document: document, scheme: .light)
        let state = EditorState()
        controller.state = state
        state.controller = controller
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        return (controller, { latest })
    }

    @Test("Dates follow Word's pictures, and codes split into their words")
    func pictures() {
        let date = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 10, day: 8, hour: 14, minute: 5).date!
        #expect(Fields.date(date, picture: "yyyy-MM-dd") == "2026-10-08")
        #expect(Fields.date(date, picture: "h:mm").hasPrefix("2:05"))
        #expect(Fields.words(" DATE \\@ \"d MMMM yyyy\" ") == ["DATE", "\\@", "d MMMM yyyy"])
        #expect(Fields.number(4, "ROMAN") == "IV")
    }

    @Test("Captions number themselves, and number again when one goes in before")
    func captions() throws {
        let (controller, latest) = makeController(["A", "B"])
        controller.textView.selectedRange = NSRange(location: 3, length: 0)
        controller.insertCaption("Figure")
        #expect(latest()?.allParagraphs.map(\.plainText) == ["A", "BFigure 1"])
        controller.textView.selectedRange = NSRange(location: 1, length: 0)
        controller.insertCaption("Figure")
        #expect(latest()?.allParagraphs.map(\.plainText) == ["AFigure 1", "BFigure 2"])

        let xml = Fixtures.text(try Fixtures.written(try #require(latest())), "word/document.xml")
        #expect(xml.contains("<w:fldChar w:fldCharType=\"begin\"/>"))
        #expect(xml.contains("<w:instrText xml:space=\"preserve\"> SEQ Figure \\* ARABIC </w:instrText>"))
        #expect(xml.contains("<w:t xml:space=\"preserve\">2</w:t></w:r><w:r><w:fldChar w:fldCharType=\"end\"/>"))
    }

    @Test("Cross-references give a bookmark's text and page, and the page number its own")
    func references() throws {
        let (controller, latest) = makeController(["Intro", "Details"])
        controller.textView.selectedRange = NSRange(location: 6, length: 7)
        controller.addBookmark("details")
        controller.textView.selectedRange = NSRange(location: 5, length: 0)
        controller.insertField("REF details \\h")
        controller.insertField("PAGEREF details \\h")
        controller.insertField("PAGE")
        controller.insertField("NUMPAGES")
        #expect(latest()?.allParagraphs.first?.plainText == "IntroDetails111")
    }

    @Test("A table of contents lists the headings with their pages, and is built afresh when they change")
    func contents() throws {
        var document = WordDocument()
        var intro = Paragraph(text: "Introduction")
        intro.properties.styleID = document.styles.ensureStyle(.heading1)
        var detail = Paragraph(text: "Detail")
        detail.properties.styleID = document.styles.ensureStyle(.heading2)
        detail.properties.pageBreakBefore = true
        document.body = [.paragraph(Paragraph(text: "")), .paragraph(intro), .paragraph(Paragraph(text: "Body")), .paragraph(detail)]
        let controller = DocumentTextController(document: document, scheme: .light)
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertTableOfContents()

        let withContents = try #require(latest)
        let texts = withContents.allParagraphs.map(\.plainText)
        #expect(texts.prefix(2) == ["Introduction\t1", "Detail\t2"])
        #expect(withContents.allParagraphs[0].properties.styleID == "TOC1")
        #expect(withContents.allParagraphs[1].properties.styleID == "TOC2")
        #expect(withContents.allParagraphs[1].inlines.first?.hyperlink?.anchor?.hasPrefix("_Toc") == true)
        let xml = Fixtures.text(try Fixtures.written(withContents), "word/document.xml")
        #expect(xml.contains(" TOC \\o &quot;1-3&quot; \\h \\z \\u "))
        #expect(xml.contains("w:anchor=\"_Toc"))

        // The heading is renamed; building the contents afresh follows it.
        let headingStart = (controller.textView.textStorage.string as NSString).range(of: "Detail", options: .backwards).location
        controller.textView.selectedRange = NSRange(location: headingStart, length: 6)
        controller.textView.insertText("Findings")
        controller.updateTableOfContents()
        #expect(latest?.allParagraphs.prefix(2).map(\.plainText) == ["Introduction\t1", "Findings\t2"])
    }

    @Test("Section, word, character and file name fields, in Word's case and number formats")
    func documentFields() {
        let (controller, latest) = makeController(["Two words", "More"])
        let state = EditorState()
        state.fileName = "Report.docx"
        controller.state = state
        controller.textView.selectedRange = NSRange(location: 10, length: 0)
        controller.insertField("SECTION")
        controller.insertField("NUMWORDS \\* CardText")
        controller.insertField("NUMCHARS")
        controller.insertField("FILENAME \\* Upper")
        // Each count takes in the results of the fields put in before it.
        #expect(latest()?.allParagraphs.last?.plainText == "1four19REPORT.DOCXMore")
        #expect(Fields.text("the quick fox", "Caps") == "The Quick Fox")
        #expect(Fields.text("the quick fox", "FirstCap") == "The quick fox")
        #expect(Fields.number(3, "Ordinal") == "3rd")
    }

    @Test("A locked field keeps its result, and a later section's fields count it")
    func lockedAndSections() {
        var first = Paragraph(text: "")
        first.section = PageSetup()
        first.inlines = Fields.inlines(code: "SECTION", result: "9", format: RunFormat())
        var locked = Paragraph(text: "")
        locked.inlines = Fields.inlines(code: "SECTION", result: "9", format: RunFormat())
        locked.inlines[0] = Inline(.runChild(xml: "<w:fldChar w:fldCharType=\"begin\" w:fldLock=\"1\"/>", display: nil), format: RunFormat())
        var second = Paragraph(text: "")
        second.inlines = Fields.inlines(code: "SECTION", result: "9", format: RunFormat())
        let updated = Fields.update([.paragraph(first), .paragraph(locked), .paragraph(second)], environment: FieldEnvironment())
        #expect(updated.flatMap(\.paragraphs).map(\.plainText) == ["1", "9", "2"])
    }

    @Test("Fields read from a file are worked out afresh, and others are left as they are")
    func fromFile() throws {
        let document = try Fixtures.document()
        let controller = DocumentTextController(document: document, scheme: .light)
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        // The fixture's PAGE field still says 1, which it is: nothing changes.
        controller.updateFields()
        #expect(latest == nil)
        let updated = Fields.update(document.body, environment: FieldEnvironment(pageOfParagraph: { _ in 7 }))
        guard case .paragraph(let paragraph) = updated[1] else {
            Issue.record("not the block expected")
            return
        }
        #expect(paragraph.plainText.hasSuffix("on page 7."))
    }
}

extension FieldUpdateTests {
    @Test func contentsSwitches() throws {
        var doc = WordDocument()
        func field(_ code: String, locked: Bool = false) -> Block {
            var p = Paragraph()
            p.inlines = Fields.inlines(code: code, result: "Cached", format: RunFormat())
            if locked { p.inlines[0].content = .runChild(xml: #"<w:fldChar w:fldCharType="begin" w:fldLock="1"/>"#, display: nil) }
            return .paragraph(p)
        }
        var heading = Paragraph(text: "Methods")
        heading.properties.styleID = "Custom"
        doc.styles.styles["Custom"] = StyleSheet.Style(id: "Custom", name: "Lab section", kind: .paragraph)
        func caption(_ name: String) -> Paragraph {
            var p = Paragraph(text: "Figure ")
            p.inlines += Fields.inlines(code: "SEQ Figure", result: "9", format: RunFormat())
            p.inlines.append(Inline(.text(" " + name)))
            return p
        }
        let a = caption("One"), b = caption("Two")
        let tc = field(#"TC "Custom entry" \f Z \l 2"#)
        doc.body = [
            field(#"TOC \t "Lab section,2" \n"#), field(#"TOC \c "Figure" \h"#),
            field(#"TOC \f Z \l "2-3" \p " — ""#), field(#"TOC \c "Figure""#, locked: true),
            .paragraph(heading), .paragraph(a), .paragraph(b), tc
        ]
        let pages = [a.id: 3, b.id: 7, heading.id: 2, tc.id: 8]
        let changed = doc.refreshFields(pages: pages, count: 8, fileName: nil)
        #expect(changed)
        let rows = doc.allParagraphs
        #expect(Array(rows.prefix(5).map(\.plainText)) == ["Methods", "Figure 1 One\t3", "Figure 2 Two\t7", "Custom entry — 8", "Cached"])
        #expect(rows.first?.properties.styleID == "TOC2")
        let saved = try Fixtures.written(doc)
        let reopened = try DOCXReader.document(fromParts: saved)
        #expect(reopened.allParagraphs.map(\.plainText) == rows.map(\.plainText))
        let spans = TableOfContents.spans(in: reopened.body)
        #expect(spans.map(\.locked) == [false, false, false, true])
        #expect(spans.first?.code == #"TOC \t "Lab section,2" \n"#)
    }
}

extension FieldUpdateTests {
    @Test func wrappedContentsKeepTitleAndControl() throws {
        let body = """
            <w:sdt><w:sdtPr><w:alias w:val="Contents"/><w:id w:val="12"/>
            <w:docPartObj><w:docPartGallery w:val="Table of Contents"/></w:docPartObj></w:sdtPr>
            <w:sdtContent><w:p><w:r><w:t>My contents</w:t></w:r></w:p>
            <w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r>
            <w:r><w:instrText> TOC \\o "1-2" \\h </w:instrText></w:r>
            <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>Old</w:t></w:r>
            <w:r><w:fldChar w:fldCharType="end"/></w:r></w:p></w:sdtContent></w:sdt>
            <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Introduction</w:t></w:r></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let heading = try #require(document.allParagraphs.last)
        let changed = document.refreshFields(pages: [heading.id: 5], count: 5, fileName: nil)
        #expect(changed)
        let saved = try Fixtures.written(document)
        let reopened = try DOCXReader.document(fromParts: saved)
        guard case .preserved(let kept) = reopened.body[0] else { Issue.record("Lost content control"); return }
        #expect(kept.content.flatMap(\.paragraphs).map(\.plainText) == ["My contents", "Introduction\t5"])
        #expect(kept.xml.contains("w:val=\"12\""))
        #expect(kept.xml.contains("Table of Contents"))
    }
}

extension FieldUpdateTests {
    @Test func filteredIndexHeadings() throws {
        func field(_ code: String) -> Paragraph {
            var p = Paragraph()
            p.inlines = Fields.inlines(code: code, result: "Cached", format: RunFormat())
            return p
        }
        var doc = WordDocument()
        let index = field(#"INDEX \h "A" \p "B-D" \b Topic"#)
        var first = field(#"XE "Book""#)
        first.inlines.insert(BookmarkAnchors.start(id: "1", name: "Topic"), at: 0)
        let excluded = field(#"XE "Apple""#)
        var last = field(#"XE "Cat""#)
        last.inlines.append(BookmarkAnchors.end(id: "1"))
        last.inlines += field(#"XE "Dog""#).inlines
        doc.body = [index, first, excluded, last].map(Block.paragraph)
        doc.refreshFields(pages: [first.id: 2, excluded.id: 3, last.id: 4], count: 4, fileName: nil)
        let saved = try DOCXReader.document(fromParts: Fixtures.written(doc))
        #expect(Array(saved.allParagraphs.prefix(4).map(\.plainText)) == ["B", "Book, 2", "C", "Cat, 4"])
        #expect(saved.allParagraphs.count == 7)
    }

    @Test func indexEntries() throws {
        var doc = WordDocument()
        func field(_ code: String) -> Paragraph {
            var p = Paragraph()
            p.inlines = Fields.inlines(code: code, result: "Cached", format: RunFormat())
            return p
        }
        let index = field(#"INDEX \e " · " \l "; " \g "–""#)
        let one = field(#"XE "Zinc" \b"#)
        let two = field(#"XE "Zinc""#)
        let duplicate = field(#"XE "Zinc""#)
        let cross = field(#"XE "Apple" \t "See Fruit""#)
        let separate = field(#"XE "Other" \f X"#)
        var start = field(#"XE "Fruit:Pear" \r Topic"#)
        start.inlines.insert(BookmarkAnchors.start(id: "8", name: "Topic"), at: 0)
        var end = Paragraph(text: "Last")
        end.inlines.append(BookmarkAnchors.end(id: "8"))
        doc.body = [index, one, two, duplicate, cross, separate, start, end].map(Block.paragraph)
        let pages = [one.id: 2, two.id: 4, duplicate.id: 4, start.id: 5, end.id: 7]
        let refreshed = doc.refreshFields(pages: pages, count: 7, fileName: nil)
        #expect(refreshed)
        let expected = ["Apple · See Fruit", "Fruit", "Pear · 5–7", "Zinc · 2; 4"]
        #expect(Array(doc.allParagraphs.prefix(4).map(\.plainText)) == expected)
        let saved = try Fixtures.written(doc)
        var reopened = try DOCXReader.document(fromParts: saved)
        #expect(Array(reopened.allParagraphs.prefix(4).map(\.plainText)) == expected)
        #expect(reopened.allParagraphs[3].inlines.contains { $0.format.style.isBold == true && $0.plainText == "2" })
        reopened.refreshFields(pages: [:], count: 7, fileName: nil)
        #expect(Array(reopened.allParagraphs.prefix(4).map(\.plainText)) == expected)
    }
}

extension FieldUpdateTests {
    @Test func fieldLinks() throws {
        let body = """
            <w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r>
            <w:r><w:instrText>HYPERLINK "https://example.org/path?a=1&amp;b=2" \\l "Here"</w:instrText></w:r>
            <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>Open</w:t></w:r>
            <w:r><w:fldChar w:fldCharType="end"/></w:r>
            <w:fldSimple w:instr="HYPERLINK \\l &quot;Chapter&quot;"><w:r><w:t>Go</w:t></w:r></w:fldSimple></w:p>
            """
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        var paragraph = try #require(doc.allParagraphs.first)
        let links = paragraph.inlines.compactMap(\.hyperlink)
        #expect(links.first?.url?.absoluteString == "https://example.org/path?a=1&b=2#Here")
        #expect(links.last?.anchor == "Chapter")
        #expect(Fields.hyperlink(#"HYPERLINK "javascript:alert(1)""#) == nil)
        #expect(Fields.hyperlink(#"HYPERLINK "file:///tmp/local""#) == nil)
        paragraph.inlines.append(Inline(.text("After")))
        doc.body[0] = .paragraph(paragraph)
        let saved = try Fixtures.written(doc)
        #expect(!Fixtures.text(saved, "word/document.xml").contains("<w:hyperlink"))
        let reopened = try DOCXReader.document(fromParts: saved)
        #expect(reopened.allParagraphs[0].inlines.compactMap(\.hyperlink) == links)
    }
}

extension FieldUpdateTests {
    @Test func nestedWordFields() throws {
        func field(_ code: String, cached: String, locked: Bool = false) -> String {
            let lock = locked ? " w:fldLock=\"true\"" : ""
            return """
            <w:r><w:fldChar w:fldCharType="begin"\(lock)/></w:r>\(code)
            <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>\(cached)</w:t></w:r>
            <w:r><w:fldChar w:fldCharType="end"/></w:r>
            """
        }
        func code(_ text: String) -> String {
            "<w:r><w:instrText xml:space=\"preserve\">\(text)</w:instrText></w:r>"
        }
        let page = field(code("PAGE"), cached: "8")
        let formula = field(code("= ") + page + code(" * 3"), cached: "24")
        let condition = field(code("IF ") + formula + code(" = 6 \"Correct value\" \"Wrong\""), cached: "Old")
        let locked = field(code("PAGE"), cached: "5", locked: true)
        let sum = field(code("= ") + locked + code(" + 1"), cached: "Old")
        let unknown = field(code("IF ") + field(code("UNKNOWN"), cached: "1") + code(" = 1 Yes No"), cached: "Keep")
        let body = "<w:p>" + condition + "<w:r><w:t>/</w:t></w:r>" + sum + "</w:p><w:p>" + unknown + "</w:p>"
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        #expect(doc.allParagraphs.map(\.plainText) == ["Old/Old", "Keep"])
        let id = doc.allParagraphs[0].id
        doc.refreshFields(pages: [id: 2], count: 8, fileName: nil)
        #expect(doc.allParagraphs.map(\.plainText) == ["Correct value/6", "Keep"])
        let saved = try Fixtures.written(doc)
        let xml = Fixtures.text(saved, "word/document.xml")
        #expect(xml.contains(">2</w:t>"))
        #expect(xml.contains(">5</w:t>"))
        var reopened = try DOCXReader.document(fromParts: saved)
        #expect(reopened.allParagraphs.map(\.plainText) == ["Correct value/6", "Keep"])
        let next = reopened.allParagraphs[0].id
        reopened.refreshFields(pages: [next: 3], count: 8, fileName: nil)
        #expect(reopened.allParagraphs.map(\.plainText) == ["Wrong/6", "Keep"])
    }
}
