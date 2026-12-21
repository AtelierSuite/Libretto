import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

/// Telling the user which of a document's fonts are not installed, and what is shown instead.
@Suite("Fonts not installed")
struct FontSubstitutionTests {
    private func run(_ text: String, font: String?) -> Inline {
        var inline = Inline(.text(text))
        inline.format.style.fontName = font
        return inline
    }

    @Test("The fonts text is set in that are not installed, each with what is drawn instead")
    func substitutions() {
        var document = WordDocument()
        document.styles.minorFont = "Calibri"
        document.body = [
            .paragraph(Paragraph(inlines: [run("Theme", font: RunStyle.minorThemeFont), run("Serif", font: "Cambria")])),
            .paragraph(Paragraph(inlines: [run("Installed", font: "Helvetica"), run("", font: "Wingdings")])),
        ]
        var unused = StyleSheet.Style(id: "Unused", name: "Unused", kind: .paragraph)
        unused.runStyle.fontName = "Garamond"
        document.styles.styles["Unused"] = unused

        let substitutions = Typography.fontSubstitutions(in: document)
        // An empty run and a style no text is in are not drawn, so they are not reported.
        #expect(substitutions == [
            FontSubstitution(requested: "Calibri", replacement: "Carlito"),
            FontSubstitution(requested: "Cambria", replacement: "Georgia"),
        ])
        // In whatever language the tests run in.
        let systemFont = String(localized: "Notice.MissingFonts.SystemFont", bundle: .engine)
        #expect(substitutions[0].label.contains("Calibri") && substitutions[0].label.contains("Carlito"))
        #expect(substitutions[1].label.contains("Cambria") && substitutions[1].label.contains("Georgia"))
        #expect(!systemFont.contains("Notice."))
        for (bold, italic) in [(false, false), (true, false), (false, true), (true, true)] {
            var style = RunStyle(fontName: "Calibri")
            style.isBold = bold
            style.isItalic = italic
            let font = Typography.font(for: style, styles: document.styles)
            #expect(font.familyName == "Carlito")
            #expect(font.fontDescriptor.symbolicTraits.contains(.traitBold) == bold)
            #expect(font.fontDescriptor.symbolicTraits.contains(.traitItalic) == italic)
        }
        // And they are drawn in what is reported.
        #expect(Typography.font(for: RunStyle(fontName: "Cambria"), styles: document.styles).familyName == "Georgia")
    }

    @Test func documentFontTable() throws {
        let body = """
            <w:p><w:r><w:rPr><w:rFonts w:ascii="MissingBook575"/></w:rPr><w:t>Test</w:t></w:r></w:p>
            """
        var parts = Fixtures.parts(body: body)
        let relationships = """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId7" Type="\(OOXML.fontTableType)" Target="fonts/office.xml"/>
            </Relationships>
            """
        let fonts = """
            <w:fonts xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
              <w:font w:name="MissingBook575"><w:altName w:val="Times New Roman"/><w:family w:val="swiss"/></w:font>
              <w:font w:name="MissingCode575"><w:pitch w:val="fixed"/></w:font>
              <w:font w:name="MissingSerif575"><w:family w:val="roman"/></w:font>
            </w:fonts>
            """
        parts["word/_rels/document.xml.rels"] = Data(relationships.utf8)
        parts["word/fonts/office.xml"] = Data(fonts.utf8)
        let document = try DOCXReader.document(fromParts: parts)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(Typography.fontSubstitutions(in: saved) == [FontSubstitution(requested: "MissingBook575", replacement: "Times New Roman")])
        for (name, family) in [("MissingBook575", "Times New Roman"), ("MissingCode575", "Courier New"), ("MissingSerif575", "Times New Roman")] {
            #expect(Typography.font(for: RunStyle(fontName: name), styles: saved.styles).familyName == family)
        }
        #expect(Typography.installedFamily(for: "MissingBook575") == nil)
    }

    @Test("A document in installed fonts has nothing to report")
    func installed() {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(inlines: [run("Text", font: "Helvetica"), run("Plain", font: nil)]))]
        #expect(Typography.fontSubstitutions(in: document).isEmpty)
    }

    @Test("An opened file reports its fonts that are not installed")
    func opened() {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(inlines: [run("Text", font: "Cambria")]))]
        #expect(LibrettoDocument(document: document).fontSubstitutions.map(\.requested) == ["Cambria"])
    }
}
