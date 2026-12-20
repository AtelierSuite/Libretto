import Foundation
import Testing
@testable import LibrettoEngine

struct PropertyTests {
    @Test func commonProperties() throws {
        for var document in [WordDocument(), try DOCXReader.document(fromParts: Fixtures.parts())] {
            document.saveAuthor = "Reviewer"
            #expect(document.editInspectorField("property/TITLE", value: "A & B") == true)
            #expect(document.editInspectorField("property/COMPANY", value: "Company") == true)
            let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
            #expect(reopened.fieldProperties["TITLE"] == "A & B")
            #expect(reopened.fieldProperties["COMPANY"] == "Company")
            #expect(reopened.fieldProperties["LASTSAVEDBY"] == "Reviewer")
            #expect(reopened.fieldProperties["MODIFIED"] != nil)
        }
    }

    @Test func privacy() throws {
        var parts = Fixtures.parts(settings: "<w:removePersonalInformation/><w:removeDateAndTime/>")
        for (key, data) in DOCXTemplate.blankPackage() where key.hasPrefix("docProps/") { parts[key] = data }
        var document = try DOCXReader.document(fromParts: parts)
        document.saveAuthor = "Reviewer"
        #expect(document.editInspectorField("property/AUTHOR", value: "Creator") == true)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        for key in ["AUTHOR", "LASTSAVEDBY", "CREATED", "MODIFIED"] {
            #expect(reopened.fieldProperties[key] == nil)
        }
    }
}
