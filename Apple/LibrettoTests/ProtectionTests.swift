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

    @Test func trackedBasePreservesDocumentContent() throws {
        let original = try read("trackedChanges", body: """
        <w:p><w:bookmarkStart w:id="1" w:name="Title"/><w:r><w:t>Original</w:t></w:r>
        <w:bookmarkEnd w:id="1"/></w:p>
        """)
        var edited = original
        var paragraph = original.allParagraphs[0]
        paragraph.inlines[1].format.style.isBold = true
        edited.body = [.paragraph(paragraph)]
        #expect(!original.permits(edited, edit: .typing))
        paragraph = original.allParagraphs[0]
        paragraph.inlines.removeFirst()
        edited.body = [.paragraph(paragraph)]
        #expect(!original.permits(edited, edit: .typing))
        edited = original
        edited.trailingXML = ["<w:p/>"]
        #expect(!original.permits(edited, edit: .typing))
    }

    @Test func trackedSplitAndDeletionPreserveOriginal() throws {
        let original = try read("trackedChanges")
        var edited = original
        var last = original.allParagraphs[0]
        var first = last.splitCopy()
        first.inlines[0].content = .text("Ori")
        first.markRevision = Revision(kind: .insertion)
        last.inlines[0].content = .text("ginal")
        last.inlines[0].revision = Revision(kind: .deletion)
        edited.body = [.paragraph(first), .paragraph(last)]
        #expect(original.permits(edited, edit: .typing))
        first.inlines[0].content = .text("Other")
        edited.body = [.paragraph(first), .paragraph(last)]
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

extension ProtectionTests {
    @Test func protectedActionsCannotCarryUnrelatedEdits() throws {
        let original = try read("forms", body: """
            <w:p><w:sdt><w:sdtPr><w:text/></w:sdtPr><w:sdtContent><w:r><w:t>Guest</w:t></w:r></w:sdtContent></w:sdt></w:p>
            <w:p><w:r><w:t>Fixed</w:t></w:r></w:p>
            """)
        let id = try #require(original.formFields.first?.id)
        var filled = original
        try #require(filled.fillForm(id, value: "Ada") == true)
        #expect(original.permits(filled, edit: .form(id, "Ada")))
        #expect(!original.permits(filled, edit: .form(id, "Other")))
        filled.body.removeLast()
        #expect(!original.permits(filled, edit: .form(id, "Ada")))
        var unlocked = original
        try #require(unlocked.stopProtection() == true)
        #expect(original.permits(unlocked, edit: .stop))
        unlocked.body.removeLast()
        #expect(!original.permits(unlocked, edit: .stop))
    }

    @Test func conflictingOrNamedPermissionsStayRestricted() throws {
        for attrs in ["w:ed=\"Ada\"", "w:edGrp=\"everyone\" w:ed=\"Ada\"", "w:edGrp=\"everyone\" w:colFirst=\"1\""] {
            let named = "<w:permStart w:id=\"1\" \(attrs)/>"
            let end = "<w:r><w:t>Restricted</w:t></w:r><w:permEnd w:id=\"1\"/></w:p>"
            let single = try read("readOnly", body: "<w:p>" + named + end)
            let duplicate = try read("readOnly", body: "<w:p><w:permStart w:id=\"1\" w:edGrp=\"everyone\"/>" + named + end)
            #expect(!single.allowsTyping)
            #expect(!duplicate.allowsTyping)
        }
    }

    @Test func editableSectionIncludesTableCells() throws {
        let original = try read("forms", body: """
            <w:tbl><w:tblGrid><w:gridCol w:w="2400"/></w:tblGrid><w:tr><w:tc><w:p><w:r><w:t>Cell</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
            <w:p><w:pPr><w:sectPr><w:formProt w:val="0"/></w:sectPr></w:pPr></w:p>
            <w:p><w:r><w:t>Locked</w:t></w:r></w:p>
            """)
        var edited = original
        guard case .table(var table) = original.body[0] else { Issue.record("No table"); return }
        var cell = original.allParagraphs[0]
        cell.inlines = [Inline(.text("Updated"))]
        table.rows[0].cells[0].blocks = [.paragraph(cell)]
        edited.body[0] = .table(table)
        #expect(original.permits(edited, edit: .table))
        #expect(original.permits(edited, edit: .typing))
        edited.body.removeLast()
        #expect(!original.permits(edited, edit: .table))
    }
}
