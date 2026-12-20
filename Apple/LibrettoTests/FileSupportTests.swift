import Foundation
import PDFKit
import Testing
@testable import LibrettoEngine

@Suite("Word file support")
struct FileSupportTests {
    @Test("Facing pages alternate their inside margin and gutter after saving")
    func facingPages() throws {
        let body = """
            <w:p><w:r><w:t>Facing</w:t><w:br w:type="page"/></w:r></w:p>
            <w:p><w:r><w:t>Facing</w:t><w:br w:type="page"/></w:r></w:p>
            <w:p><w:r><w:t>Facing</w:t></w:r></w:p>
            """
        var parts = Fixtures.parts(body: body, settings: "<w:mirrorMargins/>")
        let xml = Fixtures.text(parts, "word/document.xml").replacingOccurrences(of: "gutter=\"0\"", with: "gutter=\"360\"")
        parts["word/document.xml"] = Data(xml.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        document.pageSetup.marginLeft = 1440
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let pages = PageGeometry(setup: reopened.pageSetup, gap: 20)
        #expect(pages.shape(0).margins.left == 90)
        #expect(pages.shape(1).margins.left == 54)
        #expect(pages.shape(1).margins.right == 90)
        #expect(pages.shape(2).margins.left == 90)
        #expect(pages.textLeft == 54)
        #expect(pages.contentWidth == 504)
        #expect(pages.sides(of: 0).first?.maxX == 36)
        #expect(pages.sides(of: 1).first?.minX == 468)
        let pdf = try #require(PDFDocument(data: PDFExporter.data(from: reopened)))
        try #require(pdf.pageCount == 3)
        for (index, expected) in [90.0, 54.0, 90.0].enumerated() {
            let page = try #require(pdf.page(at: index))
            let range = try #require((page.string as NSString?)?.range(of: "Facing"))
            try #require(range.location != NSNotFound)
            #expect(abs(page.characterBounds(at: range.location).minX - expected) < 2)
        }
    }

    @Test("Paragraph indents mirror without mirrored page margins")
    func mirroredIndents() throws {
        let paragraph = """
            <w:p><w:pPr><w:ind w:left="720" w:right="240"/><w:mirrorIndents/></w:pPr>
            <w:r><w:t>Indented</w:t></w:r></w:p>
            """
        let body = paragraph + "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>" + paragraph
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let pdf = try #require(PDFDocument(data: PDFExporter.data(from: document)))
        try #require(pdf.pageCount == 2)
        for (index, expected) in [90.0, 66.0].enumerated() {
            let page = try #require(pdf.page(at: index))
            let range = try #require((page.string as NSString?)?.range(of: "Indented"))
            try #require(range.location != NSNotFound)
            #expect(abs(page.characterBounds(at: range.location).minX - expected) < 2)
        }
    }

    @Test("Word page alignment positions printed lines within the margins")
    func verticalAlignment() throws {
        let body = "<w:p><w:r><w:t>First</w:t></w:r></w:p><w:p><w:r><w:t>Last</w:t></w:r></w:p>"
        for (mode, expected) in [("top", 710.0), ("center", 404.0), ("bottom", 99.0), ("both", 710.0)] {
            var parts = Fixtures.parts(body: body)
            let xml = Fixtures.text(parts, "word/document.xml").replacingOccurrences(
                of: "</w:sectPr>", with: "<w:vAlign w:val=\"\(mode)\"/></w:sectPr>"
            )
            parts["word/document.xml"] = Data(xml.utf8)
            let document = try DOCXReader.document(fromParts: parts)
            let pdf = try #require(PDFDocument(data: PDFExporter.data(from: document)))
            try #require(pdf.pageCount == 1)
            let page = try #require(pdf.page(at: 0))
            func y(_ word: String) throws -> CGFloat {
                let range = try #require((page.string as NSString?)?.range(of: word))
                try #require(range.location != NSNotFound)
                return page.characterBounds(at: range.location).midY
            }
            let top = try y("First")
            #expect(abs(top - expected) < 20, "\(mode) first line at \(top)")
            if mode == "both" || mode == "bottom" {
                let bottom = try y("Last")
                #expect(abs(bottom - 80) < 12, "\(mode) last line at \(bottom)")
            }
        }
    }

    @Test("Vertical writing is independent of page orientation and paragraph alignment")
    func sectionWritingDirections() throws {
        let body = """
        <w:p><w:pPr><w:sectPr><w:textDirection w:val="tbRl"/></w:sectPr></w:pPr>
        <w:r><w:t>縦書き</w:t></w:r></w:p><w:p><w:r><w:t>Horizontal</w:t></w:r></w:p>
        """
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        #expect(doc.allParagraphs.first?.section?.textDirection == .down)
        #expect(doc.pageSetup.textDirection == .horizontal)
        for direction in [PageSetup.TextDirection.verticalRight, .verticalLeft, .up, .down, .horizontal] {
            doc.pageSetup.textDirection = direction
            doc.pageSetup.marginLeft += 10
            doc = try DOCXReader.document(from: DOCXWriter.data(from: doc))
            #expect(doc.pageSetup.textDirection == direction)
            #expect(doc.allParagraphs.first?.section?.textDirection == .down)
        }
    }

    @Test("Vertical alignment changes at each section boundary")
    func verticalSections() throws {
        func section(_ mode: String) -> String {
            Fixtures.finalSection.replacingOccurrences(of: "</w:sectPr>", with: "<w:vAlign w:val=\"\(mode)\"/></w:sectPr>")
        }
        func paragraph(_ text: String, _ mode: String) -> String {
            "<w:p><w:pPr>\(section(mode))</w:pPr><w:r><w:t>\(text)</w:t></w:r></w:p>"
        }
        let body = paragraph("Centered", "center") + paragraph("Bottom", "bottom") + "<w:p><w:r><w:t>Top</w:t></w:r></w:p>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let pdf = try #require(PDFDocument(data: PDFExporter.data(from: document)))
        try #require(pdf.pageCount == 3)
        for (index, item) in [("Centered", 396.0), ("Bottom", 80.0), ("Top", 710.0)].enumerated() {
            let page = try #require(pdf.page(at: index))
            let range = try #require((page.string as NSString?)?.range(of: item.0))
            try #require(range.location != NSNotFound)
            let position = page.characterBounds(at: range.location).midY
            #expect(abs(position - item.1) < 15, "Page \(index + 1) at \(position)")
        }
    }

    @Test("Page measurements accept explicit units and ignore unusable values")
    func pageMeasurements() throws {
        var parts = Fixtures.parts(body: "<w:p/>")
        let xml = Fixtures.text(parts, "word/document.xml")
            .replacingOccurrences(of: "gutter=\"0\"", with: "gutter=\"12.7mm\"")
            .replacingOccurrences(of: "left=\"1080\"", with: "left=\"2.54cm\"")
            .replacingOccurrences(of: "right=\"1080\"", with: "right=\"36pt\"")
            .replacingOccurrences(of: "top=\"1440\"", with: "top=\"NaN\"")
            .replacingOccurrences(of: "bottom=\"1440\"", with: "bottom=\"1e90\"")
        parts["word/document.xml"] = Data(xml.utf8)
        let setup = try DOCXReader.document(fromParts: parts).pageSetup
        #expect(setup.gutter == 720)
        #expect(setup.marginLeft == 1440)
        #expect(setup.marginRight == 720)
        #expect(setup.marginTop == PageSetup().marginTop)
        #expect(setup.marginBottom == PageSetup().marginBottom)
    }

    @Test("Binding gutters survive page setup edits without accumulating")
    func gutters() throws {
        var parts = Fixtures.parts(body: "<w:p/>", settings: "<w:gutterAtTop/>")
        let xml = Fixtures.text(parts, "word/document.xml").replacingOccurrences(of: "gutter=\"0\"", with: "gutter=\"360\"")
        parts["word/document.xml"] = Data(xml.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        document.pageSetup.marginTop = 720
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(reopened.pageSetup.layoutMargins.top == 1080)
        #expect(reopened.pageSetup.marginTop == 720)
        #expect(reopened.pageSetup.contentHeight == 666)
        document = reopened
        document.pageSetup.gutter = 540
        let edited = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(edited.pageSetup.layoutMargins.top == 1260)
        #expect(edited.pageSetup.marginTop == 720)
    }

    @Test("Complex script runs and percentage shading")
    func script() throws {
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: """
            <w:p><w:pPr><w:bidi/><w:shd w:val="pct25" w:fill="FFFFFF" w:color="000000"/></w:pPr>
            <w:r><w:rPr><w:rtl/><w:bCs/><w:iCs/><w:szCs w:val="36"/></w:rPr><w:t>مرحبا</w:t></w:r></w:p>
            """))
        let paragraph = try #require(document.allParagraphs.first)
        #expect(paragraph.properties.rightToLeft == true)
        #expect(paragraph.properties.shadingHex == "BFBFBF")
        let style = try #require(paragraph.inlines.first?.format.style)
        #expect(style.fontSize == 36 && style.isBold == true && style.isItalic == true)
    }

    @Test("Section note numbering restarts with the configured format")
    func notes() throws {
        let body = """
            <w:p><w:pPr><w:sectPr><w:footnotePr><w:numFmt w:val="upperRoman"/></w:footnotePr></w:sectPr></w:pPr>
            <w:r><w:footnoteReference w:id="1"/></w:r></w:p><w:p><w:r><w:footnoteReference w:id="2"/></w:r></w:p>
            """
        let settings = "<w:footnotePr><w:numStart w:val=\"4\"/><w:numRestart w:val=\"eachSect\"/></w:footnotePr>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: settings))
        #expect(NoteNumbering.numbers(in: document) == ["footnote:1": "IV", "footnote:2": "4"])
    }

    @Test("Built-in and custom properties supply fields without overwriting missing results")
    func properties() throws {
        var parts = Fixtures.parts(body: "<w:p/>")
        parts["docProps/core.xml"] = Data("<coreProperties><creator>Ada</creator></coreProperties>".utf8)
        parts["docProps/custom.xml"] = Data("<Properties><property name=\"Project Name\"><lpwstr>Tea</lpwstr></property></Properties>".utf8)
        let document = try DOCXReader.document(fromParts: parts)
        var environment = FieldEnvironment()
        environment.properties = document.fieldProperties
        let blocks = ["AUTHOR", "DOCPROPERTY \"Project Name\"", "DOCPROPERTY Unknown"].map { code in
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: code, result: "cached", format: RunFormat())
            return Block.paragraph(paragraph)
        }
        let values = Fields.update(blocks, environment: environment).flatMap(\.paragraphs).map(\.plainText)
        #expect(values == ["Ada", "Tea", "cached"])
    }

    @Test("Percentage widths keep column proportions until a column is resized")
    func preferredWidth() throws {
        let body = """
            <w:tbl><w:tblPr><w:tblW w:type="pct" w:w="2500"/></w:tblPr>
            <w:tblGrid><w:gridCol w:w="1000"/><w:gridCol w:w="3000"/></w:tblGrid>
            <w:tr><w:tc><w:p/></w:tc><w:tc><w:p/></w:tc></w:tr></w:tbl>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .table(var table) = document.body.first else { Issue.record("Missing table"); return }
        #expect(table.layoutWidths(available: 480) == [60, 180])
        TableEditing.setColumnWidth(in: &table, column: 0, to: 2000)
        #expect(table.layoutWidths(available: 480) == [100, 150])
    }
}

extension FileSupportTests {
    @Test("Empty checkbox results display their stored state and keep the form XML")
    func forms() throws {
        let body = """
            <w:p><w:r><w:fldChar w:fldCharType="begin"><w:ffData><w:checkBox><w:checked/></w:checkBox></w:ffData></w:fldChar></w:r>
            <w:r><w:instrText>FORMCHECKBOX</w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>
            <w:r><w:fldChar w:fldCharType="end"/></w:r><w:sdt><w:sdtPr><w:checkbox><w:checked w:val="0"/></w:checkbox></w:sdtPr>
            <w:sdtContent><w:r><w:t/></w:r></w:sdtContent></w:sdt></w:p>
            """
        let settings = "<w:documentProtection w:edit=\"forms\" w:enforcement=\"1\"/>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: settings))
        #expect(document.allParagraphs.first?.plainText == "☒☐")
        #expect(document.unsupportedFeatures.readOnlyFeatures.contains(.editingRestrictions))
        let xml = DOCXWriter.documentXML(document)
        #expect(xml.contains("ffData") && xml.contains("w:sdtContent") && !xml.contains("☒"))
    }
}

extension FileSupportTests {
    @Test func localNamespaceWinsWhenEditingFragments() throws {
        let bindings = ["": "urn:default", "w": OOXML.wordNamespace, "x": "urn:outer"]
        let xml = "<w:sdt xmlns:x=\"urn:local\"><x:item/></w:sdt>"
        let root = try #require(XMLLite.fragment(xml, namespaces: bindings))
        #expect(root.namespaceDeclarations["x"] == "urn:local")
        #expect(root.namespaceDeclarations[""] == "urn:default")
        let saved = try #require(XMLLite.serialize(root, inheritedNamespaces: bindings))
        #expect(saved.contains("xmlns:x=\"urn:local\""))
    }
}
