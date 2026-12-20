import Foundation
import PDFKit
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@MainActor
@Suite("Footnotes and endnotes")
struct NoteTests {
    private func makeController(text: String) -> (DocumentTextController, () -> WordDocument?) {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: text))]
        let controller = DocumentTextController(document: document, scheme: .light)
        let state = EditorState()
        controller.state = state
        state.controller = controller
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        return (controller, { latest })
    }

    @Test("A new note's ID follows the highest of its kind, however the notes changed")
    func unusedIDs() {
        var document = WordDocument()
        #expect(document.unusedNoteID(.footnote) == "1")
        document.notes += [Note(kind: .footnote, id: "2", text: ""), Note(kind: .endnote, id: "7", text: "")]
        document.notes.append(Note(kind: .footnote, id: "5", text: ""))
        #expect(document.unusedNoteID(.footnote) == "6")
        #expect(document.unusedNoteID(.endnote) == "8")
        document.notes.removeAll { $0.id == "5" }
        #expect(document.unusedNoteID(.footnote) == "3")
        document.notes.insert(Note(kind: .footnote, id: "9", text: ""), at: 0)
        #expect(document.unusedNoteID(.footnote) == "10")
        document.notes[0].id = "4"
        #expect(document.unusedNoteID(.footnote) == "5")
        document.notes = [Note(kind: .footnote, id: "x", text: "")]
        #expect(document.unusedNoteID(.footnote) == "1")
        #expect(document.unusedNoteID(.endnote) == "1")
    }

    @Test("Notes in a file are read, numbered in the order the text refers to them")
    func reads() throws {
        var parts = Fixtures.parts(body: """
            <w:p><w:r><w:t>First</w:t></w:r><w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr>\
            <w:footnoteReference w:id="5"/></w:r><w:r><w:t xml:space="preserve"> and second</w:t></w:r>\
            <w:r><w:footnoteReference w:id="2"/></w:r></w:p>
            """)
        parts["word/footnotes.xml"] = Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:footnotes xmlns:w="\(Fixtures.w)"><w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:separator/></w:r></w:p>\
            </w:footnote><w:footnote w:id="2"><w:p><w:r><w:footnoteRef/></w:r><w:r><w:t xml:space="preserve"> Two.</w:t></w:r>\
            </w:p></w:footnote><w:footnote w:id="5"><w:p><w:r><w:footnoteRef/></w:r>\
            <w:r><w:t xml:space="preserve"> Five.</w:t></w:r></w:p></w:footnote></w:footnotes>
            """.utf8)
        var rels = String(decoding: parts["word/_rels/document.xml.rels"]!, as: UTF8.self)
        rels = rels.replacingOccurrences(of: "</Relationships>", with: """
            <Relationship Id="rIdNotes" Type="\(OOXML.notesType(.footnote))" Target="footnotes.xml"/></Relationships>
            """)
        parts["word/_rels/document.xml.rels"] = Data(rels.utf8)

        let document = try DOCXReader.document(fromParts: parts)
        #expect(document.notes.map(\.text) == ["Two.", "Five."])
        let numbers = NoteNumbering.numbers(in: document)
        #expect(numbers["footnote:5"] == "1")
        #expect(numbers["footnote:2"] == "2")
        #expect(document.unsupportedFeatures.isEmpty)

        let controller = DocumentTextController(document: document, scheme: .light)
        #expect(controller.textView.text == "First1 and second2")
        // Untouched, the part is written back as it was.
        let saved = try ZipArchive.entries(in: DOCXWriter.data(from: document))
        #expect(saved["word/footnotes.xml"] == parts["word/footnotes.xml"])
    }

    @Test("A footnote inserted in a new document makes its part, separators and all")
    func inserts() throws {
        let (controller, latest) = makeController(text: "Claim. Another.")
        controller.textView.selectedRange = NSRange(location: 15, length: 0)
        let second = controller.insertNote(.footnote)
        controller.textView.selectedRange = NSRange(location: 6, length: 0)
        let first = controller.insertNote(.footnote)
        #expect(controller.textView.text == "Claim.1 Another.2")

        var document = try #require(latest())
        let numbers = NoteNumbering.numbers(in: document)
        #expect(numbers[first] == "1")
        #expect(numbers[second] == "2")
        let index = try #require(document.notes.firstIndex { $0.key == first })
        document.notes[index].text = "See the appendix."

        let parts = try ZipArchive.entries(in: DOCXWriter.data(from: document))
        let notes = String(decoding: try #require(parts["word/footnotes.xml"]), as: UTF8.self)
        #expect(notes.contains("w:type=\"separator\""))
        #expect(notes.contains("<w:t xml:space=\"preserve\"> See the appendix.</w:t>"))
        #expect(String(decoding: parts["word/settings.xml"]!, as: UTF8.self).contains("<w:footnotePr>"))
        let xml = String(decoding: parts["word/document.xml"]!, as: UTF8.self)
        #expect(xml.contains("<w:vertAlign w:val=\"superscript\"/></w:rPr><w:footnoteReference w:id=\""))

        let reread = try DOCXReader.document(fromParts: parts)
        #expect(reread.notes.first { $0.key == first }?.text == "See the appendix.")
        #expect(NoteNumbering.references(in: reread.body).count == 2)
    }

    @Test("The page a footnote is referred to on keeps room at its foot for it")
    func footOfPage() throws {
        let (controller, latest) = makeController(text: "A claim.")
        controller.textView.selectedRange = NSRange(location: 8, length: 0)
        let key = controller.insertNote(.footnote)
        var document = try #require(latest())
        let index = try #require(document.notes.firstIndex { $0.key == key })
        document.notes[index].text = "The source."
        controller.update(document: document, scheme: .light)

        let notes = try #require(controller.layoutManager.notesByPage[0])
        #expect(notes.map(\.string) == ["1 The source."])
        #expect((controller.layoutManager.noteHeights[0] ?? 0) > PageLayoutManager.noteSeparatorSpace)
        // The PDF draws them too, on its one page.
        #expect(!PDFExporter.data(from: document).isEmpty)
    }

    @Test("Deleting a reference takes its note, and the rest renumber")
    func deletes() throws {
        let (controller, latest) = makeController(text: "A B")
        controller.textView.selectedRange = NSRange(location: 1, length: 0)
        let first = controller.insertNote(.footnote)
        controller.textView.selectedRange = NSRange(location: 4, length: 0)
        let second = controller.insertNote(.endnote)
        controller.deleteNote(first)

        let document = try #require(latest())
        #expect(document.notes.map(\.key) == [second])
        #expect(controller.textView.text == "A Bi")
    }
}

extension NoteTests {
    @Test func continuedNote() throws {
        var parts = Fixtures.parts(body: #"<w:p><w:r><w:t>Claim</w:t><w:footnoteReference w:id="1"/></w:r></w:p>"#)
        let content = (1000..<2300).map(String.init).joined(separator: " ")
        parts["word/footnotes.xml"] = Data("""
            <w:footnotes xmlns:w="\(Fixtures.w)">
            <w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:t>Sources</w:t></w:r></w:p></w:footnote>
            <w:footnote w:type="continuationSeparator" w:id="0"><w:p><w:r><w:t>Continued</w:t></w:r></w:p></w:footnote>
            <w:footnote w:id="1"><w:p><w:r><w:footnoteRef/></w:r><w:r><w:t> \(content)</w:t></w:r></w:p></w:footnote>
            </w:footnotes>
            """.utf8)
        let rels = String(decoding: parts["word/_rels/document.xml.rels"]!, as: UTF8.self)
        parts["word/_rels/document.xml.rels"] = Data(rels.replacingOccurrences(of: "</Relationships>", with: """
            <Relationship Id="rIdNotes" Type="\(OOXML.notesType(.footnote))" Target="footnotes.xml"/></Relationships>
            """).utf8)
        let original = try DOCXReader.document(fromParts: parts)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let controller = DocumentTextController(document: reopened, scheme: .light)
        let pages = controller.pageCount
        #expect(pages > 1)
        let fragments = (0..<pages).flatMap { controller.layoutManager.notesByPage[$0] ?? [] }
        #expect(fragments.map(\.string).joined() == "1 " + content)
        let pdf = try #require(PDFDocument(data: PDFExporter.data(from: reopened)))
        #expect(pdf.pageCount == pages)
        var numbers: [String] = []
        for page in 0..<pages {
            let text = try #require(pdf.page(at: page)?.string)
            #expect(text.contains(page == 0 ? "Sources" : "Continued"))
            numbers += text.split(whereSeparator: \.isWhitespace).filter { $0.count == 4 && Int($0) != nil }.map(String.init)
        }
        #expect(numbers.count == 1300)
        #expect(numbers.joined(separator: " ") == content)
    }

    @Test func customMarks() throws {
        let body = """
            <w:p><w:r><w:t>Claim</w:t><w:footnoteReference w:id="1" w:customMarkFollows="1"/><w:t>†.</w:t></w:r>
            <w:r><w:t>Next</w:t><w:footnoteReference w:id="2"/></w:r></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        document.notes = [Note(kind: .footnote, id: "1", text: "Custom"), Note(kind: .footnote, id: "2", text: "Auto")]
        for copy in [document, try DOCXReader.document(from: DOCXWriter.data(from: document))] {
            let controller = DocumentTextController(document: copy, scheme: .light)
            #expect(controller.textView.text == "Claim†.Next1")
            #expect(controller.layoutManager.notesByPage[0]?.first?.string == "† Custom")
        }
    }

    @Test func sectionNotePositions() throws {
        let body = """
            <w:p><w:r><w:t>First</w:t><w:footnoteReference w:id="1"/><w:endnoteReference w:id="2"/></w:r></w:p>
            <w:p><w:pPr><w:sectPr><w:endnotePr><w:pos w:val="sectEnd"/></w:endnotePr></w:sectPr></w:pPr><w:r><w:t>Last</w:t></w:r></w:p>
            <w:p><w:pPr><w:pageBreakBefore/></w:pPr><w:r><w:t>Next</w:t><w:endnoteReference w:id="3"/></w:r></w:p>
            """
        let settings = #"<w:footnotePr><w:pos w:val="beneathText"/></w:footnotePr>"#
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: settings))
        document.notes = [Note(kind: .footnote, id: "1", text: "Below"), Note(kind: .endnote, id: "2", text: "Section"),
                          Note(kind: .endnote, id: "3", text: "Document")]
        let controller = DocumentTextController(document: document, scheme: .light)
        let layout = controller.layoutManager
        #expect(layout.notesByPage[0]?.count == 2)
        #expect(layout.notesByPage[0]?.last?.string.hasSuffix("Section") == true)
        #expect(layout.notesByPage[1]?.last?.string.hasSuffix("Document") == true)
        let top = try #require(layout.noteTops[0])
        #expect(top > layout.geometry.shape(0).margins.top)
        #expect(top < layout.geometry.shape(0).margins.top + 100)
    }

    @Test func restartOnEachPage() throws {
        let body = """
            <w:p><w:r><w:t>First</w:t><w:footnoteReference w:id="1"/></w:r></w:p>
            <w:p><w:r><w:t>Second</w:t><w:footnoteReference w:id="2"/></w:r></w:p>
            <w:p><w:pPr><w:pageBreakBefore/></w:pPr><w:r><w:t>Third</w:t><w:footnoteReference w:id="3"/></w:r></w:p>
            """
        let settings = "<w:footnotePr><w:numFmt w:val=\"upperRoman\"/><w:numStart w:val=\"4\"/><w:numRestart w:val=\"eachPage\"/></w:footnotePr>"
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: settings))
        document.notes = (1...3).map { Note(kind: .footnote, id: String($0), text: "Source \($0)") }
        let controller = DocumentTextController(document: document, scheme: .light)
        #expect(controller.pageCount == 2)
        #expect(controller.textView.text == "FirstIV\nSecondV\nThirdIV")
        #expect(controller.layoutManager.notesByPage[1]?.first?.string == "IV Source 3")
        #expect(controller.context.noteNumbers["footnote:3"] == "IV")
        controller.flush()
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: controller.document))
        #expect(NoteNumbering.references(in: reopened.body).map(\.id) == ["1", "2", "3"])
        #expect(PrintedPages(document: reopened).count == 2)
    }
}
