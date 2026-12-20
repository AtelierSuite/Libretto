import Foundation
import Testing
@testable import LibrettoEngine

struct StructuralRevisionTests {
    @Test func previousNumbering() throws {
        let body = """
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/>
        <w:numberingChange w:id="2" w:original="%1:3:1:."/></w:numPr></w:pPr><w:r><w:t>Item</w:t></w:r></w:p>
        <w:p><w:r><w:fldChar w:fldCharType="begin"><w:numberingChange w:id="4" w:original="1."/></w:fldChar></w:r>
        <w:r><w:instrText> LISTNUM </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>
        <w:r><w:t>2.</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        #expect(document.hasRevisions)
        document.resolveRevisions(accept: false)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let list = try #require(saved.allParagraphs.first?.properties.list)
        let level = try #require(saved.numbering.level(0, of: list.numberingID))
        #expect(level.start == 3)
        #expect(level.format == "upperRoman")
        #expect(level.text == "%1.")
        #expect(saved.allParagraphs.last?.plainText == "1.")
        #expect(!saved.hasRevisions)
    }

    private let table = """
    <w:tbl>
    <w:tblPr><w:tblW w:type="dxa" w:w="4000"/><w:tblPrChange w:id="1"><w:tblPr><w:tblW w:type="dxa" w:w="3000"/></w:tblPr></w:tblPrChange></w:tblPr>
    <w:tblGrid><w:gridCol w:w="4000"/><w:tblGridChange w:id="2"><w:tblGrid><w:gridCol w:w="3000"/></w:tblGrid></w:tblGridChange></w:tblGrid>
    <w:tr><w:trPr><w:trHeight w:val="720"/><w:trPrChange w:id="3"><w:trPr><w:trHeight w:val="360"/></w:trPr></w:trPrChange></w:trPr>
    <w:tc><w:tcPr><w:shd w:fill="FF0000"/><w:tcPrChange w:id="4"><w:tcPr><w:shd w:fill="0000FF"/></w:tcPr></w:tcPrChange></w:tcPr>
    <w:p><w:r><w:t>Keep</w:t></w:r></w:p></w:tc></w:tr>
    <w:tr><w:tc><w:tcPr><w:vMerge w:val="restart"/><w:cellMerge w:id="5" w:vMerge="rest"/></w:tcPr><w:p/></w:tc></w:tr>
    </w:tbl>
    """

    @Test func resolveOneChange() throws {
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: table))
        #expect(document.structuralChanges.count == 5)
        let change = try #require(document.structuralChanges.first { $0.id.hasPrefix("grid/") })
        #expect(document.resolveStructure(change.id, accept: false) == true)
        #expect(document.resolveStructure(change.id, accept: false) == false)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.structuralChanges.count == 4)
        guard case .table(let result) = saved.body.first else { Issue.record("Missing table"); return }
        #expect(result.gridColumns == [3000])
        #expect(result.preferredWidth == 200)
        #expect(result.rows[0].cells[0].shadingHex == "FF0000")
    }

    @Test(arguments: [true, false])
    func tableChanges(accept: Bool) throws {
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: table))
        #expect(document.hasRevisions)
        guard case .table(var original) = document.body.first else { Issue.record("Missing table"); return }
        original.rows[0].cells[0].blocks = [.paragraph(Paragraph(text: "Edited"))]
        document.body[0] = .table(original)
        document = try DOCXReader.document(from: DOCXWriter.data(from: document))
        document.resolveRevisions(accept: accept)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(!saved.hasRevisions)
        guard case .table(let result) = saved.body.first else { Issue.record("Missing table"); return }
        #expect(result.preferredWidth == (accept ? 200 : 150))
        #expect(result.gridColumns == [accept ? 4000 : 3000])
        #expect(result.rows[0].height == (accept ? 720 : 360))
        #expect(result.rows[0].cells[0].shadingHex == (accept ? "FF0000" : "0000FF"))
        #expect(result.rows[0].cells[0].plainText == "Edited")
        #expect(result.rows[1].cells[0].verticalMerge == (accept ? .restart : nil))
    }

    @Test(arguments: [true, false])
    func reviewPairedMove(accept: Bool) throws {
        let body = """
        <w:p><w:moveFromRangeStart w:id="1" w:name="move1"/><w:moveFrom w:id="2"><w:r><w:delText>Text</w:delText></w:r></w:moveFrom>
        <w:moveFromRangeEnd w:id="1"/></w:p>
        <w:p><w:moveToRangeStart w:id="3" w:name="move1"/><w:moveTo w:id="4"><w:r><w:t>Text</w:t></w:r></w:moveTo>
        <w:moveToRangeEnd w:id="3"/><w:ins w:id="5"><w:r><w:t>Later</w:t></w:r></w:ins></w:p>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let change = try #require(document.structuralChanges.first)
        let resolved = document.resolveStructure(change.id, accept: accept)
        #expect(resolved)
        let saved = try DOCXWriter.data(from: document)
        let reopened = try DOCXReader.document(from: saved)
        #expect(reopened.structuralChanges.isEmpty)
        #expect(reopened.allParagraphs.map(\.plainText) == (accept ? ["", "TextLater"] : ["Text", "Later"]))
        #expect(reopened.allParagraphs.last?.inlines.last?.revision?.kind == .insertion)
        #expect(!Fixtures.text(reopened.package.parts, "word/document.xml").contains("w:move"))
    }

    @Test(arguments: [true, false])
    func reviewMultiParagraphMove(accept: Bool) throws {
        let body = """
        <w:moveFromRangeStart w:id="1" w:name="pair"/>
        <w:p><w:pPr><w:rPr><w:moveFrom w:id="2"/></w:rPr></w:pPr>
        <w:r><w:t>A</w:t></w:r><w:moveFrom w:id="3"><w:r><w:delText>X</w:delText></w:r></w:moveFrom></w:p>
        <w:p><w:moveFrom w:id="4"><w:r><w:delText>Y</w:delText></w:r></w:moveFrom>
        <w:moveFromRangeEnd w:id="1"/><w:r><w:t>B</w:t></w:r></w:p>
        <w:p><w:pPr><w:rPr><w:moveTo w:id="5"/></w:rPr></w:pPr>
        <w:r><w:t>C</w:t></w:r><w:moveToRangeStart w:id="6" w:name="pair"/>
        <w:moveTo w:id="7"><w:r><w:t>X</w:t></w:r></w:moveTo></w:p>
        <w:p><w:moveTo w:id="8"><w:r><w:t>Y</w:t></w:r></w:moveTo><w:r><w:t>D</w:t></w:r></w:p>
        <w:moveToRangeEnd w:id="6"/>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let change = try #require(document.structuralChanges.first)
        let resolved = document.resolveStructure(change.id, accept: accept)
        #expect(resolved)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(!reopened.hasRevisions)
        #expect(reopened.allParagraphs.map(\.plainText) == (accept ? ["AB", "CX", "YD"] : ["AX", "YB", "CD"]))
        #expect(!Fixtures.text(reopened.package.parts, "word/document.xml").contains("w:move"))
    }

    @Test(arguments: [true, false])
    func sectionsAndMoves(accept: Bool) throws {
        let section = """
        <w:sectPr><w:pgMar w:left="1000"/><w:sectPrChange w:id="1"><w:sectPr><w:pgMar w:left="2000"/></w:sectPr></w:sectPrChange></w:sectPr>
        """
        let body = """
        <w:p><w:pPr>\(section)</w:pPr><w:moveFromRangeStart w:id="2"/><w:moveFrom w:id="3"><w:r><w:delText>Old</w:delText></w:r></w:moveFrom>
        <w:moveFromRangeEnd w:id="2"/><w:moveToRangeStart w:id="4"/><w:moveTo w:id="5"><w:r><w:t>New</w:t></w:r></w:moveTo><w:moveToRangeEnd w:id="4"/></w:p>
        """
        var parts = Fixtures.parts(body: body)
        parts["word/document.xml"] = Data(Fixtures.text(parts, "word/document.xml").replacingOccurrences(of: Fixtures.finalSection, with: section).utf8)
        var document = try DOCXReader.document(fromParts: parts)
        #expect(document.hasRevisions)
        document.resolveRevisions(accept: accept)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(!reopened.hasRevisions)
        #expect(reopened.pageSetup.marginLeft == (accept ? 1000 : 2000))
        #expect(reopened.allParagraphs.first?.section?.marginLeft == (accept ? 1000 : 2000))
        #expect(reopened.allParagraphs.first?.plainText == (accept ? "New" : "Old"))
    }
}
