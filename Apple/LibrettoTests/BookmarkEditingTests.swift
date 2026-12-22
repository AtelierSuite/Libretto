import Testing
@testable import LibrettoEngine

struct BookmarkEditingTests {
    @Test func renameAndReopen() throws {
        let xml = """
            <w:p><w:bookmarkStart w:id="12" w:name="Old"/><w:r><w:t>Title</w:t></w:r><w:bookmarkEnd w:id="12"/>
            <w:hyperlink w:anchor="Old"><w:r><w:t>Link</w:t></w:r></w:hyperlink>
            <w:r><w:fldChar w:fldCharType="begin"/></w:r>
            <w:r><w:instrText> PAGEREF "O</w:instrText></w:r><w:r><w:instrText>ld" \\h </w:instrText></w:r>
            <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>1</w:t></w:r>
            <w:r><w:fldChar w:fldCharType="end"/></w:r>
            <w:bookmarkStart w:id="0" w:name="Other"/><w:bookmarkEnd w:id="0"/></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: xml))
        #expect(document.nextBookmarkID == "1")
        #expect(document.changeBookmark("Old", to: "other") == false)
        #expect(document.changeBookmark("Old", to: "New") == true)
        var saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(BookmarkAnchors.names(in: saved.body) == ["New", "Other"])
        let runs = saved.allParagraphs[0].inlines
        #expect(runs.compactMap { $0.hyperlink?.anchor } == ["New"])
        #expect(Fields.fields(in: runs).first?.code == " PAGEREF New \\h ")
        #expect(saved.changeBookmark("New", to: nil) == true)
        #expect(BookmarkAnchors.names(in: saved.body) == ["Other"])
    }
}
