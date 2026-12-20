import Foundation
import Testing
@testable import LibrettoEngine

struct FormTests {
    private func control(_ properties: String, text: String = "Placeholder", block: Bool = false) -> String {
        let run = "<w:r><w:rPr><w:b/></w:rPr><w:t>\(text)</w:t></w:r>"
        let sdt = """
            <w:sdt><w:sdtPr><w:alias w:val="Answer"/>\(properties)</w:sdtPr>
            <w:sdtContent>\(block ? "<w:p>\(run)</w:p>" : run)</w:sdtContent></w:sdt>
            """
        return block ? sdt : "<w:p>\(sdt)</w:p>"
    }

    private func legacy(_ type: String, _ definition: String) -> String {
        """
        <w:p><w:r><w:fldChar w:fldCharType="begin"><w:ffData><w:name w:val="Input"/>\(definition)</w:ffData></w:fldChar></w:r>
        <w:r><w:instrText>\(type)</w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>
        <w:r><w:t>old</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>
        """
    }

    @Test func controls() throws {
        let body = control("<w:text/><w:showingPlcHdr/>") + control("<w:richText/>", block: true)
            + control("<w:dropDownList><w:listItem w:displayText=\"Blue\" w:value=\"B\"/></w:dropDownList>")
            + control("<w:date><w:dateFormat w:val=\"dd/MM/yyyy\"/></w:date>")
            + control("<w14:checkbox xmlns:w14=\"http://schemas.microsoft.com/office/word/2010/wordml\"><w14:checked w14:val=\"0\"/></w14:checkbox>")
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let fields = document.formFields
        try #require(fields.count == 5)
        #expect(fields[0].value.isEmpty)
        #expect(!document.fillForm(fields[2].id, value: "Red") == true)
        #expect(!document.fillForm(fields[3].id, value: "2026-02-30") == true)
        let answers = [" Tea & coffee ", "One", "Blue", "2026-10-09", "1"]
        for (field, answer) in zip(fields, answers) { #expect(document.fillForm(field.id, value: answer) == true) }
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.formFields.map(\.value) == answers)
        let xml = DOCXWriter.documentXML(saved)
        #expect(xml.contains("09/10/2026") && xml.contains("lastValue=\"B\"") && xml.contains("w14:checked"))
        #expect(!xml.contains("showingPlcHdr") && xml.contains("<w:b"))
    }

    @Test func protectedControls() throws {
        let body = control("<w:lock w:val=\"contentLocked\"/>") + control("<w:dataBinding w:xpath=\"/a\"/>")
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let before = document
        for field in document.formFields { #expect(!document.fillForm(field.id, value: "No") == true) }
        #expect(document == before)
    }

    @Test func legacyFields() throws {
        let body = legacy("FORMTEXT", "<w:textInput><w:maxLength w:val=\"3\"/><w:format w:val=\"Uppercase\"/></w:textInput>")
            + legacy("FORMCHECKBOX", "<w:checkBox><w:checked w:val=\"0\"/></w:checkBox>")
            + legacy("FORMDROPDOWN", "<w:ddList><w:listEntry w:val=\"A\"/><w:listEntry w:val=\"B\"/></w:ddList>")
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let fields = document.formFields
        try #require(fields.count == 3)
        #expect(!document.fillForm(fields[0].id, value: "long") == true)
        #expect(document.fillForm(fields[0].id, value: "abc") == true)
        #expect(document.fillForm(fields[1].id, value: "1") == true)
        #expect(document.fillForm(fields[2].id, value: "B") == true)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(reopened.formFields.map(\.value) == ["ABC", "1", "B"])
        #expect(reopened.allParagraphs.map(\.plainText) == ["ABC", "☒", "B"])
    }
}
