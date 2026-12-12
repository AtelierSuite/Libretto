import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Document library", .serialized)
struct DocumentLibraryTests {
    private let recordsKey = "DocumentLibrary.Records"
    private let currentKey = "DocumentLibrary.Current"

    @available(iOS 27.3, *)
    private func withCleanLibrary(_ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let records = defaults.data(forKey: recordsKey)
        let current = defaults.string(forKey: currentKey)
        defaults.removeObject(forKey: recordsKey)
        defaults.removeObject(forKey: currentKey)
        defer {
            for record in DocumentLibrary.records { try? FileManager.default.removeItem(atPath: record.id) }
            defaults.set(records, forKey: recordsKey)
            defaults.set(current, forKey: currentKey)
        }
        try await body()
    }

    @Test("A created document is found by a heading, changed in its file, and read back")
    func createFindChangeRead() async throws {
        guard #available(iOS 27.3, *) else { return }
        try await withCleanLibrary {
            let markdown = "# Trip\n\n## Packing\n\n- Passport"
            let content = try NewDocumentFormat.markdown.document(from: markdown)
            let entity = try DocumentLibrary.create(content, named: "Trip Notes", format: .markdown)
            #expect(entity.name == "Trip Notes")
            #expect(entity.headings == ["# Trip", "## Packing"])
            #expect(entity.url?.pathExtension == "md")

            let found = try await DocumentQuery().entities(matching: "packing")
            #expect(found.map(\.id) == [entity.id])

            try DocumentLibrary.change(entity) { try DocumentAutomation.append("- Charger", to: &$0, inSection: "Packing") }
            let saved = try String(contentsOf: try #require(entity.url), encoding: .utf8)
            #expect(saved == "# Trip\n\n## Packing\n\n- Passport\n- Charger\n")
            #expect(DocumentLibrary.records.first?.wordCount == 4)

            let again = try DocumentLibrary.create(content, named: "Trip Notes", format: .markdown)
            #expect(again.name == "Trip Notes 2")
        }
    }

    @Test("A Word document is saved as one and keeps its formatting through a change")
    func wordDocument() async throws {
        guard #available(iOS 27.3, *) else { return }
        try await withCleanLibrary {
            let content = try NewDocumentFormat.word.document(from: "# Minutes\n\nWe met.")
            let entity = try DocumentLibrary.create(content, named: "Minutes", format: .word)
            #expect(entity.kind == String(localized: "Intent.Kind.Word", table: "Intents"))
            try DocumentLibrary.change(entity) { DocumentAutomation.replace("met", with: "agreed", in: &$0) }
            let (read, type) = try DocumentLibrary.open(entity)
            #expect(type.conforms(to: .openXMLDocument))
            #expect(DocumentAutomation.text(of: read) == "# Minutes\n\nWe agreed.")
        }
    }

    @Test("With nothing named and nothing on screen, the document to use is asked for")
    func target() async throws {
        guard #available(iOS 27.3, *) else { return }
        try await withCleanLibrary {
            struct Ask: Error {}
            #expect(throws: Ask.self) { try DocumentLibrary.target(nil, else: Ask()) }
            let entity = try DocumentLibrary.create(WordDocument(), named: "On Screen", format: .word)
            DocumentLibrary.makeCurrent(try #require(entity.url))
            #expect(try DocumentLibrary.target(nil, else: Ask()).id == entity.id)
            DocumentLibrary.resignCurrent(try #require(entity.url))
            #expect(DocumentLibrary.current == nil)
        }
    }
}
