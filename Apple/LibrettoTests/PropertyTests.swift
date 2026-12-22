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

extension PropertyTests {
    @Test func customValuesKeepTheirTypesAndNames() throws {
        var parts = Fixtures.parts()
        parts["docProps/custom.xml"] = Data("""
            <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
             xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">
            <property name="Project Name" pid="2"><vt:lpwstr>Tea</vt:lpwstr></property>
            <property name="Reviewed" pid="3"><vt:bool>false</vt:bool></property>
            <property name="Count" pid="4"><vt:i4>3</vt:i4></property>
            <property name="Rate" pid="5"><vt:r8>1.2</vt:r8></property>
            <property name="Title" pid="6"><vt:lpwstr>Custom</vt:lpwstr></property>
            <property name="Deadline" pid="7"><vt:filetime>2026-01-01T00:00:00Z</vt:filetime></property>
            </Properties>
            """.utf8)
        var doc = try DOCXReader.document(fromParts: parts)
        #expect(doc.fieldProperties["TITLE"] == nil)
        #expect(doc.propertyFields.last?.kind == .date)
        #expect(doc.propertyFields.last?.locked == false)
        #expect(doc.editInspectorField("property/TITLE", value: "Main") == true)
        #expect(doc.editInspectorField("property/custom/2", value: "2.5") == false)
        #expect(doc.editInspectorField("property/custom/3", value: "nan") == false)
        #expect(doc.editInspectorField("property/custom/5", value: "Now") == false)
        #expect(doc.editInspectorField("property/custom/5", value: "2026-02-29") == false)
        #expect(doc.editInspectorField("property/custom/5", value: "2028-02-29") == true)
        let inputs = ["Café & Tea", "1", "-8", "2.5", "Other"]
        for (i, input) in inputs.enumerated() {
            #expect(doc.editInspectorField("property/custom/\(i)", value: input) == true)
        }
        let saved = try Fixtures.written(doc)
        let xml = Fixtures.text(saved, "docProps/custom.xml")
        #expect(xml.contains("<vt:i4>-8</vt:i4>"))
        #expect(xml.contains("<vt:bool>true</vt:bool>"))
        #expect(xml.contains("pid=\"7\""))
        let reopened = try DOCXReader.document(fromParts: saved)
        #expect(reopened.fieldProperties["TITLE"] == "Main")
        #expect(reopened.fieldProperties["PROJECT NAME"] == "Café & Tea")
        let fields = reopened.propertyFields.filter { $0.id.hasPrefix("property/custom/") }
        #expect(fields.first?.title == "Project Name")
        #expect(fields.map(\.value) == inputs + ["2028-02-29"])
        #expect(reopened.fieldProperties["DEADLINE"] == "2028-02-29T00:00:00Z")
    }

    @Test func protectedAndMalformedDates() throws {
        let xml = Data("""
            <Properties><property name="Due"><date>2026-01-01T01:02:03.456+09:00</date></property>
            <property name="Invalid"><filetime>2026-04-31T12:00:00Z</filetime></property></Properties>
            """.utf8)
        var parts = Fixtures.parts(settings: #"<w:documentProtection w:edit="forms" w:enforcement="1"/>"#)
        parts["docProps/custom.xml"] = xml
        var doc = try DOCXReader.document(fromParts: parts)
        #expect(doc.propertyFields.allSatisfy { $0.locked })
        #expect(doc.editInspectorField("property/custom/0", value: "2028-01-01") == false)
        #expect(doc.stopProtection() == true)
        #expect(doc.editInspectorField("property/custom/1", value: "2028-01-01") == false)
        #expect(doc.editInspectorField("property/custom/0", value: "2028-01-01") == true)
        let reopened = try DOCXReader.document(fromParts: Fixtures.written(doc))
        #expect(reopened.fieldProperties["DUE"] == "2028-01-01T01:02:03.456+09:00")
        #expect(reopened.fieldProperties["INVALID"] == "2026-04-31T12:00:00Z")
    }

    @Test func metadataDates() {
        var environment = FieldEnvironment()
        environment.properties = [
            "CREATED": "2014-07-05T12:00:00Z", "MODIFIED": "2018-07-05T12:00:00.123Z",
            "LASTPRINTED": "2020-07-05T12:00:00", "DEADLINE": "2024-03-01T23:58:17.1234567-07:00"
        ]
        func result(_ code: String) -> String? {
            var sequences: [String: Int] = [:]
            return Fields.result(of: Fields.words(code), paragraph: Paragraph(), environment: environment,
                                 bookmarks: [:], sequences: &sequences)
        }
        #expect(result(#"CREATEDATE \@ yyyy"#) == "2014")
        #expect(result(#"SAVEDATE \@ yyyy"#) == "2018")
        #expect(result(#"PRINTDATE \@ yyyy"#) == "2020")
        #expect(result(#"DOCPROPERTY Deadline \@ "yyyy-MM-dd HH:mm:ss""#) == "2024-03-01 23:58:17")
        environment.properties = [:]
        #expect(result("CREATEDATE") == nil)
        #expect(result("PRINTDATE") == nil)
        #expect(result("SAVEDATE") == nil)
    }
}
