import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Document automation")
struct DocumentAutomationTests {
    private let report = """
    # Report

    Opening words.

    ## Budget

    Spend less on taxis.

    - Taxis
    - Trains

    ## Schedule

    Start in May.
    """

    private func markdownFile(_ text: String) throws -> WordDocument {
        try DocumentFile.read(Data(text.utf8), format: .markdown)
    }

    @Test("Rich text reads back as Markdown and gives its outline")
    func richText() {
        let document = MarkdownReader.document(from: report)
        #expect(DocumentAutomation.text(of: document) == report)
        #expect(DocumentAutomation.outline(of: document) == ["# Report", "## Budget", "## Schedule"])
    }

    @Test("A Markdown file's headings are its # lines, and a section reads up to the next heading at its level")
    func markdownSections() throws {
        let document = try markdownFile(report)
        #expect(DocumentAutomation.outline(of: document) == ["# Report", "## Budget", "## Schedule"])
        let budget = try DocumentAutomation.section(named: "budget", in: document)
        #expect(DocumentAutomation.text(of: document, blocks: budget)
            == "## Budget\n\nSpend less on taxis.\n\n- Taxis\n- Trains\n")
        let whole = try DocumentAutomation.section(named: "Report", in: document)
        #expect(whole == 0..<document.body.count)
        #expect(throws: DocumentAutomation.Failure.noSection("Costs")) {
            try DocumentAutomation.section(named: "Costs", in: document)
        }
    }

    @Test("A heading is found by the start of its name when only one starts that way")
    func headingByPrefix() {
        let document = MarkdownReader.document(from: "# Introduction\n\n# Interviews\n\n# Summary")
        #expect(DocumentAutomation.heading(named: "Sum", in: document)?.text == "Summary")
        #expect(DocumentAutomation.heading(named: "In", in: document) == nil)
        #expect(DocumentAutomation.heading(named: "ｉｎｔｒｏｄｕｃｔｉｏｎ", in: document)?.text == "Introduction")
    }

    @Test("Finding names the heading each match is under")
    func find() {
        let document = MarkdownReader.document(from: report)
        #expect(DocumentAutomation.find("TAXI", in: document) == ["Budget › Spend less on taxis.", "Budget › Taxis"])
        #expect(DocumentAutomation.find("   ", in: document).isEmpty)
    }

    @Test("Text added to rich text takes the document's own heading and list styles, at the end of a section")
    func appendRich() throws {
        var document = MarkdownReader.document(from: report)
        try DocumentAutomation.append("### Fares\n\n1. Buses", to: &document, inSection: "Budget")
        let text = DocumentAutomation.text(of: document)
        #expect(text.contains("- Trains\n\n### Fares\n\n1. Buses\n\n## Schedule"))
        let added = document.body.compactMap { block -> Paragraph? in
            guard case .paragraph(let paragraph) = block, paragraph.plainText == "Buses" else { return nil }
            return paragraph
        }.first
        let list = try #require(added?.properties.list)
        #expect(document.numbering.kind(of: list.numberingID) == .numbered)
    }

    @Test("A new document's empty paragraph gives way to what is added")
    func appendToEmpty() throws {
        var document = WordDocument()
        try DocumentAutomation.append("Hello", to: &document)
        #expect(DocumentAutomation.text(of: document) == "Hello")
        #expect(throws: DocumentAutomation.Failure.nothingToAdd) {
            try DocumentAutomation.append("  \n", to: &document)
        }
    }

    @Test("Lines added to a Markdown file are set apart by blank lines, above the next heading")
    func appendMarkdownFile() throws {
        var document = try markdownFile(report)
        try DocumentAutomation.append("- Buses", to: &document, inSection: "Budget")
        #expect(DocumentAutomation.text(of: document).contains("- Trains\n- Buses\n\n## Schedule"))
        try DocumentAutomation.append("Signed off.", to: &document)
        #expect(DocumentAutomation.text(of: document).hasSuffix("Start in May.\n\nSigned off."))
    }

    @Test("Rewriting a section keeps its heading and the sections around it")
    func rewriteSection() throws {
        var document = try markdownFile(report)
        #expect(try DocumentAutomation.wordCount(of: document, section: "Budget") == 6)
        try DocumentAutomation.rewrite("Walk more.", in: &document, section: "Budget")
        #expect(DocumentAutomation.text(of: document)
            == "# Report\n\nOpening words.\n\n## Budget\n\nWalk more.\n\n## Schedule\n\nStart in May.")
        try DocumentAutomation.rewrite("Done.", in: &document)
        #expect(DocumentAutomation.text(of: document) == "Done.")
    }

    @Test("Replacing keeps each run's formatting, finds words split across runs, and leaves tracked changes alone")
    func replace() {
        var bold = RunFormat()
        bold.style.isBold = true
        var tracked = Inline(.text("cat"))
        tracked.revision = Revision(kind: .insertion, author: "A", date: nil)
        var document = WordDocument()
        document.body = [
            .paragraph(Paragraph(inlines: [Inline(.text("The c")), Inline(.text("at sat"), format: bold)])),
            .paragraph(Paragraph(inlines: [tracked])),
        ]
        #expect(DocumentAutomation.occurrences(of: "cat", in: document) == 1)
        #expect(DocumentAutomation.replace("cat", with: "dog", in: &document) == 1)
        guard case .paragraph(let first) = document.body[0] else { Issue.record("Not a paragraph"); return }
        #expect(first.plainText == "The dog sat")
        #expect(first.inlines.map(\.format.style.isBold) == [nil, true])
        guard case .paragraph(let second) = document.body[1] else { Issue.record("Not a paragraph"); return }
        #expect(second.plainText == "cat")
    }

    @Test("Replacing reaches into tables")
    func replaceInTables() {
        var document = MarkdownReader.document(from: "| Item | Cost |\n| --- | --- |\n| Taxi | 10 |")
        #expect(DocumentAutomation.replace("Taxi", with: "Bus", in: &document) == 1)
        #expect(DocumentAutomation.text(of: document).contains("| Bus | 10 |"))
    }
}
