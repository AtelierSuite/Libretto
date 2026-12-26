import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("Document grid")
struct DocumentGridTests {
    private static let body = """
        <w:p><w:pPr><w:ind w:leftChars="200" w:left="400" w:firstLineChars="100" w:firstLine="200"/>\
        <w:spacing w:beforeLines="50" w:before="120" w:afterLines="0" w:after="60"/></w:pPr>\
        <w:r><w:t>一字下げの段落</w:t></w:r></w:p>\
        <w:p><w:pPr><w:pStyle w:val="Hung"/></w:pPr><w:r><w:t>Hung</w:t></w:r></w:p>\
        <w:p><w:pPr><w:snapToGrid w:val="0"/></w:pPr><w:r><w:t>Off the grid</w:t></w:r></w:p>\
        <w:p><w:pPr><w:spacing w:line="360" w:lineRule="auto"/></w:pPr><w:r><w:t>One and a half</w:t></w:r></w:p>\
        <w:p><w:pPr><w:spacing w:line="300" w:lineRule="exact"/></w:pPr><w:r><w:t>Exactly</w:t></w:r></w:p>
        """

    private func document(grid: String? = "<w:docGrid w:type=\"lines\" w:linePitch=\"360\"/>") throws -> WordDocument {
        var parts = Fixtures.parts(body: Self.body)
        var xml = Fixtures.text(parts, "word/document.xml")
        xml = xml.replacingOccurrences(of: "<w:cols w:space=\"720\"/>", with: "<w:cols w:space=\"720\"/>" + (grid ?? ""))
        parts["word/document.xml"] = Data(xml.utf8)
        var styles = Fixtures.text(parts, "word/styles.xml")
        styles = styles.replacingOccurrences(of: "</w:styles>", with: """
            <w:style w:type="paragraph" w:styleId="Hung"><w:name w:val="Hung"/><w:basedOn w:val="Normal"/>\
            <w:pPr><w:ind w:hangingChars="150" w:hanging="1"/></w:pPr><w:rPr><w:sz w:val="40"/></w:rPr></w:style></w:styles>
            """)
        parts["word/styles.xml"] = Data(styles.utf8)
        return try DOCXReader.document(fromParts: parts)
    }

    @Test("Indents in characters and spacing in lines win over the measures beside them")
    func units() throws {
        let document = try document()
        let first = try #require(document.allParagraphs.first).properties
        // 11 point type: a character is 220 twips wide. A line of the grid is 360 twips.
        #expect(first.indentLeft == 440)
        #expect(first.indentFirstLine == 220)
        #expect(first.spacingBefore == 180)
        #expect(first.spacingAfter == 60)
        // The style's own 20 point type.
        #expect(document.styles.styles["Hung"]?.paragraphProperties.indentFirstLine == -600)
        #expect(document.styles.styles["Hung"]?.isModified == false)
        #expect(try self.document(grid: nil).allParagraphs.first?.properties.spacingBefore == 120)
    }

    @Test("A document read and written back keeps its measures in characters, and a changed indent drops them")
    func writing() throws {
        var document = try document()
        let untouched = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(untouched.contains("w:firstLineChars=\"100\""))
        #expect(untouched.contains("w:docGrid"))

        guard case .paragraph(var paragraph) = document.body[0] else {
            Issue.record("not the block expected")
            return
        }
        paragraph.properties.indentFirstLine = 720
        document.body[0] = .paragraph(paragraph)
        let changed = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(!changed.contains("firstLineChars"))
        #expect(changed.contains("w:firstLine=\"720\""))
        #expect(changed.contains("w:leftChars=\"200\""))
    }

    @Test("Lines keep to the grid's pitch, unless the paragraph is off the grid or its lines are an exact height")
    func pitch() throws {
        let document = try document()
        #expect(document.pageSetup.linePitch == 360)
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let rendered = DocumentRenderer.render(document.body, context: context, finalSection: document.pageSetup).string
        func style(_ text: String) -> NSParagraphStyle? {
            let range = (rendered.string as NSString).range(of: text)
            return rendered.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        }
        // The document's own spacing of 1.08 lines, of one line of the grid.
        #expect(abs((style("一字下げ")?.minimumLineHeight ?? 0) - 18 * 259 / 240) < 0.001)
        // 20 point type takes two of the grid's lines.
        #expect(abs((style("Hung")?.minimumLineHeight ?? 0) - 36 * 259 / 240) < 0.001)
        #expect(style("Off the grid")?.minimumLineHeight == 0)
        #expect(style("One and a half")?.minimumLineHeight == 27)
        #expect(style("Exactly")?.minimumLineHeight == 15)
        #expect(style("Exactly")?.maximumLineHeight == 15)

        let plain = try self.document(grid: "<w:docGrid w:linePitch=\"360\"/>")
        #expect(plain.pageSetup.linePitch == nil)
    }
}
