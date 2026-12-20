import Testing
@testable import LibrettoEngine

struct ProtectionTests {
    private func read(_ mode: String, extra: String = "", body: String = "<w:p><w:r><w:t>Original</w:t></w:r></w:p>") throws -> WordDocument {
        let settings = "<w:documentProtection w:edit=\"\(mode)\" w:enforcement=\"1\" \(extra)/>"
        return try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: settings))
    }

    @Test func stopAndReopen() throws {
        var document = try read("readOnly")
        #expect(!document.allowsTyping && !document.allowsComments && !document.allowsForms)
        let locked = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(locked.protection?.mode == .readOnly)
        #expect(document.stopProtection() == true)
        #expect(locked.allowsTyping == false)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.protection == nil)
        var protected = try read("forms", extra: "w:hash=\"test\"")
        #expect(protected.allowsForms && !protected.allowsTyping)
        #expect(protected.stopProtection() == false)
    }

    @Test func commentsAndTracking() throws {
        let comments = try read("comments")
        #expect(comments.allowsComments && !comments.allowsTyping && !comments.allowsForms)
        var forged = comments
        forged.body = [.paragraph(Paragraph(text: "Replacement"))]
        #expect(!comments.permits(forged, edit: .comment))
        let original = try read("trackedChanges")
        #expect(original.trackRevisions)
        var edited = original
        var paragraph = original.allParagraphs[0]
        var insertion = Inline(.text(" new"))
        paragraph.inlines.append(insertion)
        edited.body = [.paragraph(paragraph)]
        #expect(!original.permits(edited, edit: .typing))
        #expect(!comments.permits(edited, edit: .comment))
        insertion.revision = Revision(kind: .insertion)
        paragraph.inlines[1] = insertion
        edited.body = [.paragraph(paragraph)]
        #expect(original.permits(edited, edit: .typing))
        edited.trackRevisions = false
        #expect(!original.permits(edited, edit: .typing))
    }

    @Test func unclosedRangeIsNotEditable() throws {
        let original = try read("readOnly", body: """
        <w:p><w:permStart w:id="4" w:edGrp="everyone"/><w:r><w:t>After</w:t></w:r></w:p>
        """)
        #expect(!original.allowsTyping)
    }

    @Test func editableRange() throws {
        let original = try read("readOnly", body: """
        <w:p><w:r><w:t>Before</w:t></w:r><w:permStart w:id="4" w:edGrp="everyone"/>
        <w:r><w:t>Inside</w:t></w:r><w:permEnd w:id="4"/><w:r><w:t>After</w:t></w:r></w:p>
        """)
        #expect(original.allowsTyping)
        for index in [0, 2, 4] {
            var edited = original
            var paragraph = original.allParagraphs[0]
            guard paragraph.inlines.indices.contains(index) else { Issue.record("Missing permission markers"); return }
            paragraph.inlines[index] = Inline(.text("Edited"))
            edited.body = [.paragraph(paragraph)]
            #expect(original.permits(edited, edit: .typing) == (index == 2))
        }
    }
}
