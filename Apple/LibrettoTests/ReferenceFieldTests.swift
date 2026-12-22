import Foundation
import Testing
@testable import LibrettoEngine

struct ReferenceFieldTests {
    @Test func relativeReferenceOmitsSharedAncestors() throws {
        let levels = [0, 1, 2, 1, 1, 2, 2]
        let body = levels.enumerated().map { index, level in
            let target = index == 6 ? #"<w:bookmarkStart w:id="1" w:name="Final"/><w:bookmarkEnd w:id="1"/>"# : ""
            return """
            <w:p><w:pPr><w:numPr><w:ilvl w:val="\(level)"/><w:numId w:val="1"/></w:numPr></w:pPr>\(target)</w:p>
            """
        }.joined()
        var parts = Fixtures.parts(body: body)
        let numbering = """
        <w:numbering xmlns:w="\(Fixtures.w)"><w:abstractNum w:abstractNumId="0">
        <w:lvl w:ilvl="0"><w:start w:val="4"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/></w:lvl>
        <w:lvl w:ilvl="1"><w:start w:val="3"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1.%2."/></w:lvl>
        <w:lvl w:ilvl="2"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1.%2.%3."/></w:lvl>
        </w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>
        """
        parts["word/numbering.xml"] = Data(numbering.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        var source = document.allParagraphs[2]
        source.inlines = Fields.inlines(code: #"REF Final \r"#, result: "old", format: RunFormat())
        document.body[2] = .paragraph(source)
        document.refreshFields(pages: [:], count: 1, fileName: nil)
        #expect(document.allParagraphs[2].plainText == "5.2")
    }

    @Test func numberedReferences() throws {
        let body = """
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>Section</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="1"/><w:numId w:val="1"/></w:numPr></w:pPr>
        <w:bookmarkStart w:id="2" w:name="Intro"/><w:r><w:t>Intro</w:t></w:r><w:bookmarkEnd w:id="2"/></w:p>
        """
        var parts = Fixtures.parts(body: body)
        let numbering = Fixtures.numbering.replacingOccurrences(of: "%1.", with: "Part %1.")
            .replacingOccurrences(of: "Part %1.%2)", with: "%2.")
        parts["word/numbering.xml"] = Data(numbering.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        for flag in ["n", "w", "r", "w \\t", "n \\p"] {
            var paragraph = Paragraph(inlines: Fields.inlines(code: "REF Intro \\\(flag)", result: "old", format: RunFormat()))
            paragraph.properties.list = ListReference(numberingID: 1, level: 1)
            document.body.append(.paragraph(paragraph))
        }
        document.refreshFields(pages: [:], count: 1, fileName: nil)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let above = String(localized: "Fields.Above", bundle: .engine)
        #expect(saved.allParagraphs.dropFirst(2).map(\.plainText) == ["a", "Part 1.a", "a", "1.a", "a " + above])
    }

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
