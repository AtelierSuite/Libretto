import Foundation
import Testing
@testable import LibrettoEngine

struct ReferenceFieldTests {
    @Test func refreshAfterLayout() throws {
        let body = """
        <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:bookmarkStart w:id="2" w:name="Intro"/>
        <w:r><w:t>Chapter one</w:t></w:r><w:bookmarkEnd w:id="2"/></w:p>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let first = try #require(document.allParagraphs.first)
        for code in ["STYLEREF Heading1", "PAGEREF Intro", "REF Intro", "FILENAME", "NUMPAGES", "=2+3"] {
            document.body.append(.paragraph(Paragraph(inlines: Fields.inlines(code: code, result: "old", format: RunFormat()))))
        }
        #expect(document.refreshFields(pages: [first.id: 4], count: 6, fileName: "Notes.docx") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.allParagraphs.map(\.plainText) == ["Chapter one", "Chapter one", "4", "Chapter one", "Notes.docx", "6", "5"])
    }
}
