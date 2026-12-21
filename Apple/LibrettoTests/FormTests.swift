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

    private func mappedDocument(_ body: String, xml: String) throws -> WordDocument {
        var parts = Fixtures.parts(body: body)
        let rels = "word/_rels/document.xml.rels"
        let original = String(decoding: try #require(parts[rels]), as: UTF8.self)
        let link = #"<Relationship Id="custom" Type="urn:test/customXml" Target="../customXml/item1.xml"/>"#
        parts[rels] = Data(original.replacingOccurrences(of: "</Relationships>", with: link + "</Relationships>").utf8)
        parts["customXml/item1.xml"] = Data(xml.utf8)
        parts["customXml/_rels/item1.xml.rels"] = Data(#"<Relationships><Relationship Id="p" Type="urn:test/customXmlProps" Target="itemProps1.xml"/></Relationships>"#.utf8)
        parts["customXml/itemProps1.xml"] = Data(#"<datastoreItem itemID="{test}"/>"#.utf8)
        return try DOCXReader.document(fromParts: parts)
    }

    @Test func resizeMappedRows() throws {
        func binding(_ path: String) -> String {
            #"<w:dataBinding w:storeItemID="{test}" w:prefixMappings="xmlns:x='urn:test'" w:xpath="\#(path)"/>"#
        }
        let path = "/x:form[1]/x:person"
        let name = control("<w:text/>" + binding(path + "[1]/x:name[1]/text()"), text: "Ada")
        let box = control("<w14:checkbox><w14:checked w14:val=\"1\"/></w14:checkbox>" + binding(path + "[1]/@active"), text: "☒")
        let body = """
            <w:sdt xmlns:w15="http://schemas.microsoft.com/office/word/2012/wordml"
                   xmlns:w14="http://schemas.microsoft.com/office/word/2010/wordml">
              <w:sdtPr><w15:repeatingSection/>\(binding(path))</w:sdtPr>
              <w:sdtContent><w:sdt><w:sdtPr><w15:repeatingSectionItem/></w:sdtPr>
                <w:sdtContent>\(name)\(box)</w:sdtContent>
              </w:sdt></w:sdtContent>
            </w:sdt>
            """
        let part = "customXml/item1.xml"
        let xml = #"<form xmlns="urn:test"><person active="true"><name>Ada</name></person><footer/></form>"#
        var document = try mappedDocument(body, xml: xml.replacingOccurrences(of: "<person ", with: "<person id=\"private\" "))
        let count = try #require(document.formFields.first)
        #expect(count.locked)
        #expect(document.fillForm(count.id, value: "2") == false)
        document.package.parts[part] = Data(xml.utf8)
        #expect(document.fillForm(count.id, value: "102") == false)
        try #require(document.fillForm(count.id, value: "3") == true)
        document = try DOCXReader.document(from: DOCXWriter.data(from: document))
        try #require(document.formFields.map(\.value) == ["3", "Ada", "1", "", "0", "", "0"])
        #expect(document.fillForm(document.formFields[5].id, value: "Zoë & 小林") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let tree = try XMLLite.parse(#require(saved.package.parts[part]))
        #expect(tree.children.map(\.name) == ["person", "person", "person", "footer"])
        #expect(tree.children.compactMap { $0.attribute("active") } == ["true", "false", "false"])
        #expect(tree.children.compactMap { $0.firstChild(named: "name")?.text } == ["Ada", "", "Zoë & 小林"])
        try #require(document.fillForm(document.formFields[0].id, value: "1") == true)
        let shrunk = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let after = try XMLLite.parse(#require(shrunk.package.parts[part]))
        #expect(after.children.map(\.name) == ["person", "footer"])
        #expect(shrunk.formFields.map(\.value) == ["1", "Ada", "1"])
    }

    @Test func mappedRepeatingRows() throws {
        func row(_ index: Int, name: String) -> String {
            let field = control("<w:text/><w:dataBinding w:storeItemID=\"{test}\" w:xpath=\"/form/person[\(index)]/@name\"/>", text: name)
            return """
                <w:sdt><w:sdtPr><w15:repeatingSectionItem/></w:sdtPr>
                <w:sdtContent>\(field)\(control("<w:text/>"))</w:sdtContent></w:sdt>
                """
        }
        let body = """
            <w:sdt xmlns:w15="http://schemas.microsoft.com/office/word/2012/wordml">
            <w:sdtPr><w15:repeatingSection/><w:dataBinding w:storeItemID="{test}" w:xpath="/form/person"/></w:sdtPr>
            <w:sdtContent>\(row(1, name: "Ada"))\(row(2, name: "Leo"))</w:sdtContent></w:sdt>
            """
        var document = try mappedDocument(body,
            xml: #"<form><person name="Ada"/><person name="Leo"/></form>"#)
        let fields = document.formFields
        try #require(fields.map(\.locked) == [true, false, true, false, true])
        #expect(document.fillForm(fields[0].id, value: "1") == false)
        #expect(document.fillForm(fields[3].id, value: "Mia") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let xml = try XMLLite.parse(#require(saved.package.parts["customXml/item1.xml"]))
        #expect(xml.children.compactMap { $0.attribute("name") } == ["Ada", "Mia"])
        #expect(saved.formFields.map(\.value) == ["2", "Ada", "Placeholder", "Mia", "Placeholder"])
    }

    @Test func mappedAttributes() throws {
        let list = #"<w:dropDownList><w:listItem w:displayText="Red" w:value="R"/><w:listItem w:displayText="Blue" w:value="B"/></w:dropDownList>"#
        let choice = control(list + #"<w:dataBinding w:storeItemID="{test}" w:prefixMappings="xmlns:a='urn:color'" w:xpath="/form/@a:color"/>"#)
        let date = control(#"<w:date><w:storeMappedDataAs w:val="dateTime"/></w:date><w:dataBinding w:storeItemID="{test}" w:xpath="/form/day/text()"/>"#)
        let locked = control(#"<w:text/><w:lock w:val="contentLocked"/><w:dataBinding w:storeItemID="{test}" w:xpath="/form/@color"/>"#)
        let check = control("""
            <w14:checkbox xmlns:w14="http://schemas.microsoft.com/office/word/2010/wordml"><w14:checked w14:val="0"/></w14:checkbox>
            <w:dataBinding w:storeItemID="{test}" w:xpath="/form/ok"/>
            """)
        var document = try mappedDocument(choice + date + locked + check,
            xml: #"<form xmlns:b="urn:color" b:color="R" color="untouched"><day>old</day><ok>false</ok></form>"#)
        let fields = document.formFields
        try #require(fields.map(\.locked) == [false, false, true, false])
        #expect(document.fillForm(fields[0].id, value: "Blue") == true)
        #expect(document.fillForm(fields[1].id, value: "2024-02-29") == true)
        #expect(document.fillForm(fields[2].id, value: "No") == false)
        #expect(document.fillForm(fields[3].id, value: "1") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let xml = try XMLLite.parse(#require(saved.package.parts["customXml/item1.xml"]))
        #expect(xml.qualifiedAttributes["b:color"] == "B")
        #expect(xml.qualifiedAttributes["color"] == "untouched")
        #expect(xml.firstChild(named: "ok")?.text == "true")
        #expect(xml.firstChild(named: "day")?.text == "2024-02-29T00:00:00Z")
    }

    @Test func mappedText() throws {
        let binding = #"<w:text/><w:dataBinding w:storeItemID="{TEST}" w:prefixMappings="xmlns:x='urn:test'" w:xpath="/x:root[1]/x:name[2]"/>"#
        let unbound = try DOCXReader.document(fromParts: Fixtures.parts(body: control(binding)))
        #expect(unbound.formFields.first?.locked == true)
        var document = try mappedDocument(control(binding),
            xml: #"<root xmlns="urn:test"><name>One</name><name>Two</name></root>"#)
        let field = try #require(document.formFields.first)
        #expect(!field.locked)
        #expect(document.fillForm(field.id, value: "A & B") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let xml = try XMLLite.parse(#require(saved.package.parts["customXml/item1.xml"]))
        #expect(xml.children.map(\.text) == ["One", "A & B"])
        #expect(saved.allParagraphs.first?.plainText == "A & B")
    }

    @Test func nestedInlineControls() throws {
        let body = """
        <w:p><w:sdt><w:sdtPr><w:richText/></w:sdtPr><w:sdtContent>
        <w:r><w:t>By </w:t></w:r>
        <w:sdt><w:sdtPr><w:alias w:val="Name"/><w:text/></w:sdtPr>
        <w:sdtContent><w:r><w:rPr><w:b/></w:rPr><w:t>Guest</w:t></w:r></w:sdtContent></w:sdt>
        <w:sdt><w:sdtPr><w:lock w:val="contentLocked"/><w:text/></w:sdtPr>
        <w:sdtContent><w:r><w:t>!</w:t></w:r></w:sdtContent></w:sdt>
        </w:sdtContent></w:sdt></w:p>
        """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let fields = document.formFields
        try #require(fields.map(\.locked) == [false, true])
        #expect(document.fillForm(fields[1].id, value: "?") == false)
        #expect(document.fillForm(fields[0].id, value: "Ana") == true)
        #expect(document.allParagraphs.first?.plainText == "By Ana!")
        #expect(document.allParagraphs.first?.inlines.first?.displayRuns?[1].format.style.isBold == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.formFields.map(\.value) == ["Ana", "!"])
        #expect(saved.allParagraphs.first?.plainText == "By Ana!")
        let locked = body.replacingOccurrences(of: "<w:richText/>", with: #"<w:lock w:val="sdtContentLocked"/>"#)
        let restricted = try DOCXReader.document(fromParts: Fixtures.parts(body: locked))
        #expect(restricted.formFields.map(\.locked) == [true, true])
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

    @Test func pictureControls() throws {
        let graphic = DrawingWriter.pictureGraphic(relationshipID: "rId8", id: 1)
        let run = """
            <w:r><w:drawing xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
            xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
            <wp:inline><wp:extent cx="914400" cy="457200"/>\(graphic)</wp:inline></w:drawing></w:r>
            """
        let body = [run, run + run].map {
            "<w:p><w:sdt><w:sdtPr><w:picture/><w:showingPlcHdr/></w:sdtPr><w:sdtContent>\($0)</w:sdtContent></w:sdt></w:p>"
        }.joined()
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let fields = document.formFields
        try #require(fields.map(\.locked) == [false, true])
        let value = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC"
        #expect(document.fillForm(fields[0].id, value: value) == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        guard case .paragraph(let paragraph) = saved.body.first else { Issue.record("Missing paragraph"); return }
        let image = try #require(paragraph.inlines.first?.displayImage)
        #expect(image.width == 72 && image.height == 36)
        #expect(saved.package.data(forRelationship: image.relationshipID) == Data(base64Encoded: value))
        #expect(DOCXWriter.documentXML(saved).components(separatedBy: "showingPlcHdr").count == 2)
    }

    @Test func sharedPictureBinding() throws {
        let graphic = DrawingWriter.pictureGraphic(relationshipID: "rId8", id: 1)
        let run = """
            <w:r><w:drawing xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
            xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
            <wp:inline><wp:extent cx="914400" cy="457200"/>\(graphic)</wp:inline></w:drawing></w:r>
            """
        func picture(_ path: String, locked: Bool = false) -> String {
            let lock = locked ? #"<w:lock w:val="contentLocked"/>"# : ""
            return """
                <w:p><w:sdt><w:sdtPr>\(lock)<w:dataBinding w:storeItemID="{test}" w:xpath="\(path)"/>
                <w:showingPlcHdr/><w:picture/></w:sdtPr><w:sdtContent>\(run)</w:sdtContent></w:sdt></w:p>
                """
        }
        let part = "customXml/item1.xml"
        func make(_ locked: Bool) throws -> WordDocument {
            let body = picture("/form/photo") + picture("/form[1]/photo[1]/text()", locked: locked)
            return try mappedDocument(body, xml: "<form><photo/><note>Keep</note></form>")
        }
        let value = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC"
        let locked = try make(true)
        #expect(locked.formFields.map(\.locked) == [true, true])
        var document = try make(false)
        let field = try #require(document.formFields.first)
        let before = document.package.parts[part]
        #expect(document.fillForm(field.id, value: "AAAA") == false)
        #expect(document.package.parts[part] == before)
        try #require(document.fillForm(field.id, value: value) == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let xml = try XMLLite.parse(#require(saved.package.parts[part]))
        #expect(xml.firstChild(named: "photo")?.text == value)
        #expect(xml.firstChild(named: "note")?.text == "Keep")
        let ids = saved.body.compactMap { block -> String? in
            guard case .paragraph(let paragraph) = block else { return nil }
            return paragraph.inlines.first?.displayImage?.relationshipID
        }
        try #require(ids.count == 2)
        #expect(ids[0] == ids[1])
        #expect(saved.package.data(forRelationship: ids[0]) == Data(base64Encoded: value))
    }

    @Test func protectedControls() throws {
        let body = control("<w:lock w:val=\"contentLocked\"/>") + control("<w:dataBinding w:xpath=\"/a\"/>")
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let before = document
        for field in document.formFields { #expect(!document.fillForm(field.id, value: "No") == true) }
        #expect(document == before)
    }

    @Test func formattedAnswers() throws {
        let runs = """
        <w:r><w:t>Hi </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>Guest</w:t></w:r>
        <w:r><w:rPr><w:i/></w:rPr><w:t>!</w:t></w:r>
        """
        let body = "<w:p><w:sdt><w:sdtPr><w:richText/></w:sdtPr><w:sdtContent>\(runs)</w:sdtContent></w:sdt></w:p>"
            + legacy("FORMTEXT", "<w:textInput/>").replacingOccurrences(of: "<w:r><w:t>old</w:t></w:r>", with: runs)
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        for field in document.formFields {
            #expect(document.fillForm(field.id, value: "Hi Zoë 🎼!") == true)
        }
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.formFields.map(\.value) == ["Hi Zoë 🎼!", "Hi Zoë 🎼!"])
        let pieces = try #require(saved.allParagraphs[0].inlines.first?.displayRuns)
        try #require(pieces.map(\.text) == ["Hi ", "Zoë 🎼", "!"])
        #expect(pieces[1].format.style.isBold == true)
        #expect(pieces[2].format.style.isItalic == true)
        let legacyRuns = saved.allParagraphs[1].inlines.filter { !$0.plainText.isEmpty }
        try #require(legacyRuns.map(\.plainText) == ["Hi ", "Zoë 🎼", "!"])
        #expect(legacyRuns[1].format.style.isBold == true)
        #expect(legacyRuns[2].format.style.isItalic == true)
    }

    @Test func formattedLegacyDate() throws {
        let definition = #"<w:textInput><w:type w:val="date"/><w:format w:val="dd/MM/yyyy"/></w:textInput>"#
        let body = legacy("FORMTEXT", definition).replacingOccurrences(of: ">old<", with: ">27/02/2024<")
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let field = try #require(document.formFields.first)
        #expect(field.value == "2024-02-27")
        #expect(document.fillForm(field.id, value: "2024-02-29") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.formFields.first?.value == "2024-02-29")
        #expect(saved.allParagraphs.first?.plainText == "29/02/2024")
        let date = try #require(Fields.dateFormatter(picture: "dd/MM/yyyy").date(from: "29/02/2024"))
        let day = DateFormatter()
        day.locale = Locale.current
        day.dateFormat = "EEEE"
        #expect(Fields.date(date, picture: "dddd 'day' dd") == day.string(from: date) + " day 29")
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

extension FormTests {
    @Test func repeatingRows() throws {
        let body = """
          <w:tbl xmlns:w15="http://schemas.microsoft.com/office/word/2012/wordml">
          <w:tblGrid><w:gridCol w:w="2200"/></w:tblGrid>
          <w:sdt><w:sdtPr><w15:repeatingSection/></w:sdtPr><w:sdtContent>
          <w:sdt><w:sdtPr><w:id w:val="7"/><w15:repeatingSectionItem/></w:sdtPr><w:sdtContent>
          <w:tr w14:paraId="00112233"><w:trPr><w:trHeight w:val="320"/></w:trPr>
          <w:tc><w:tcPr/>\(control("<w:text/>", text: "Ada"))</w:tc></w:tr>
          </w:sdtContent></w:sdt></w:sdtContent></w:sdt></w:tbl>
          """
        func read(_ xml: String) throws -> WordDocument {
            try DOCXReader.document(fromParts: Fixtures.parts(body: xml, settings: "<w:documentProtection w:edit=\"forms\" w:enforcement=\"1\"/>"))
        }
        var doc = try read(body)
        let original = doc
        let id = try #require(doc.formFields.first?.id)
        try #require(doc.fillForm(id, value: "2") == true)
        #expect(original.permits(doc, edit: .form(id, "2")))
        guard case .preserved(let block) = doc.body.first, case .table(let table) = block.content.first else {
            Issue.record("Missing table")
            return
        }
        #expect(table.rows.count == 2)
        #expect(block.xml.components(separatedBy: "00112233").count == 2)
        #expect(block.xml.components(separatedBy: "w:trHeight").count == 3)
        let name = try #require(doc.formFields.last?.id)
        try #require(doc.fillForm(name, value: "Jo") == true)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: doc))
        #expect(saved.formFields.map(\.value) == ["2", "Ada", "Jo"])
        for xml in [body.replacingOccurrences(of: "<w:tcPr/>", with: "<w:tcPr><w:vMerge/></w:tcPr>"),
                    body.replacingOccurrences(of: "<w:trPr>", with: "<w:trPr><w:ins w:id=\"1\"/>")] {
            let restricted = try read(xml)
            #expect(restricted.formFields.first?.locked == true)
        }
    }

    @Test func repeatSections() throws {
        let body = """
          <w:sdt xmlns:w15="http://schemas.microsoft.com/office/word/2012/wordml">
          <w:sdtPr><w:alias w:val="People"/><w15:repeatingSection/></w:sdtPr>
          <w:sdtContent><w:sdt><w:sdtPr><w:id w:val="10"/><w15:repeatingSectionItem/></w:sdtPr>
          <w:sdtContent><w:p><w:r><w:t>Name</w:t></w:r>
          <w:sdt><w:sdtPr><w:alias w:val="Person"/><w:id w:val="11"/><w:text/></w:sdtPr>
          <w:sdtContent><w:r><w:t>Ada</w:t></w:r></w:sdtContent></w:sdt>
          </w:p></w:sdtContent></w:sdt></w:sdtContent></w:sdt>
          """
        func read(_ xml: String) throws -> WordDocument {
            try DOCXReader.document(fromParts: Fixtures.parts(body: xml, settings: "<w:documentProtection w:edit=\"forms\" w:enforcement=\"1\"/>"))
        }
        var doc = try read(body)
        let count = try #require(doc.formFields.first?.id)
        #expect(doc.formFields.map(\.value) == ["1", "Ada"])
        #expect(doc.fillForm(count, value: "0") == false)
        #expect(doc.fillForm(count, value: "2000000000") == false)
        let original = doc
        try #require(doc.fillForm(count, value: "2") == true)
        #expect(original.permits(doc, edit: .form(count, "2")))
        #expect(doc.formFields.map(\.value) == ["2", "Ada", ""])
        let name = try #require(doc.formFields.last?.id)
        try #require(doc.fillForm(name, value: "Jo & Li") == true)
        let saved = try Fixtures.written(doc)
        #expect(Fixtures.text(saved, "word/document.xml").components(separatedBy: "w:val=\"11\"").count == 2)
        doc = try DOCXReader.document(fromParts: saved)
        #expect(doc.formFields.map(\.value) == ["2", "Ada", "Jo & Li"])
        let remove = try #require(doc.formFields.first?.id)
        #expect(doc.fillForm(remove, value: "1") == true)
        #expect(doc.formFields.map(\.value) == ["1", "Ada"])
        let fixed = try read(body.replacingOccurrences(of: "<w15:repeatingSection/>", with:
            "<w15:repeatingSection><w15:doNotAllowInsertDeleteSection/></w15:repeatingSection>"))
        #expect(fixed.formFields.map(\.locked) == [true, false])
        let locked = try read(body.replacingOccurrences(of: "<w15:repeatingSection/>", with:
            "<w:lock w:val=\"contentLocked\"/><w15:repeatingSection/>"))
        #expect(locked.formFields.map(\.locked) == [true, true])
    }
}
