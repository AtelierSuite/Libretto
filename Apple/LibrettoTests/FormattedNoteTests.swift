import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite struct FormattedNoteTests {
    private static let footnotes = """
        <w:footnotes xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:separator/></w:r></w:p></w:footnote>\
        <w:footnote w:id="1"><w:p><w:pPr><w:pStyle w:val="FootnoteText"/></w:pPr>\
        <w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr><w:footnoteRef/></w:r>\
        <w:r><w:t xml:space="preserve"> See </w:t></w:r>\
        <w:r><w:rPr><w:i/></w:rPr><w:t>The Title</w:t></w:r>\
        <w:r><w:t xml:space="preserve">, at </w:t></w:r>\
        <w:hyperlink r:id="rId1"><w:r><w:t>example.com</w:t></w:r></w:hyperlink>\
        <w:r><w:t>.</w:t></w:r></w:p></w:footnote></w:footnotes>
        """

    private func document() throws -> WordDocument {
        var parts = Fixtures.parts(body: """
            <w:p><w:r><w:t>Text</w:t></w:r><w:r><w:footnoteReference w:id="1"/></w:r></w:p>\
            <w:p><w:commentRangeStart w:id="0"/><w:r><w:t>Noted</w:t></w:r><w:commentRangeEnd w:id="0"/>\
            <w:r><w:commentReference w:id="0"/></w:r></w:p>
            """)
        parts["word/footnotes.xml"] = Data(Self.footnotes.utf8)
        parts["word/_rels/footnotes.xml.rels"] = Data("""
            <Relationships xmlns="\(OOXML.packageRelationshipsNamespace)">\
            <Relationship Id="rId1" Type="\(OOXML.hyperlinkType)" Target="https://example.com/" TargetMode="External"/>\
            </Relationships>
            """.utf8)
        parts["word/comments.xml"] = Data("""
            <w:comments xmlns:w="\(Fixtures.w)">\
            <w:comment w:id="0" w:author="A"><w:p><w:r><w:annotationRef/></w:r>\
            <w:r><w:t xml:space="preserve">Make this </w:t></w:r>\
            <w:r><w:rPr><w:b/></w:rPr><w:t>bold</w:t></w:r></w:p></w:comment></w:comments>
            """.utf8)
        var rels = String(decoding: parts["word/_rels/document.xml.rels"]!, as: UTF8.self)
        rels = rels.replacingOccurrences(of: "</Relationships>", with: """
            <Relationship Id="rIdNotes" Type="\(OOXML.notesType(.footnote))" Target="footnotes.xml"/>\
            <Relationship Id="rIdComments" Type="\(OOXML.commentsType)" Target="comments.xml"/></Relationships>
            """)
        parts["word/_rels/document.xml.rels"] = Data(rels.utf8)
        return try DOCXReader.document(fromParts: parts)
    }

    @Test func aNoteIsReadWithItsFormattingAndItsOwnLinks() throws {
        let note = try #require(try document().notes.first)
        #expect(note.text == "See The Title, at example.com.")
        let inlines = try #require(note.paragraphs.first?.inlines)
        #expect(inlines.contains { $0.plainText == "The Title" && $0.format.style.isItalic == true })
        #expect(inlines.first { $0.plainText == "example.com" }?.hyperlink?.url?.absoluteString == "https://example.com/")
    }

    @Test func editingANotesTextKeepsTheFormattingAroundTheChange() throws {
        var document = try document()
        document.notes[0].text = "See also The Title, at example.com."
        let inlines = try #require(document.notes[0].paragraphs.first?.inlines)
        #expect(inlines.contains { $0.plainText == "The Title" && $0.format.style.isItalic == true })
        #expect(FormattedText.plainText(of: document.notes[0].paragraphs, skipsLeadingSpace: true) == document.notes[0].text)

        let reread = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let note = try #require(reread.notes.first)
        #expect(note.text == "See also The Title, at example.com.")
        #expect(note.paragraphs.first?.inlines.contains { $0.plainText == "The Title" && $0.format.style.isItalic == true } == true)
        #expect(note.paragraphs.first?.inlines.contains { $0.hyperlink != nil } == true)
        #expect(note.originalXML?.contains("footnoteRef") == true)
    }

    @Test func typingInsideFormattedTextTakesItsFormatting() throws {
        var document = try document()
        document.notes[0].text = "See The Long Title, at example.com."
        let italic = document.notes[0].paragraphs[0].inlines.first { $0.format.style.isItalic == true }
        #expect(italic?.plainText == "The Long Title")
    }

    @Test func aNewLineSplitsTheNoteIntoParagraphsOfTheSameStyle() throws {
        var document = try document()
        document.notes[0].text = "See The Title, at example.com.\nMore."
        #expect(document.notes[0].paragraphs.count == 2)
        #expect(document.notes[0].paragraphs[1].properties.styleID == "FootnoteText")
        #expect(document.notes[0].paragraphs[1].plainText == "More.")
    }

    @Test func aCommentKeepsItsFormattingWhenItsTextIsEdited() throws {
        var document = try document()
        #expect(document.comments[0].paragraphs.first?.inlines.contains { $0.format.style.isBold == true } == true)
        document.comments[0].text = "Please make this bold"
        let reread = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let comment = try #require(reread.comments.first)
        #expect(comment.text == "Please make this bold")
        #expect(comment.paragraphs.first?.inlines.first { $0.format.style.isBold == true }?.plainText == "bold")
        let shown = comment.formattedText(styles: reread.styles)
        #expect(shown.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    }
}
