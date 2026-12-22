import CoreText
import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("Fonts by script")
struct FontScriptTests {
    private static let mixed = """
        <w:p><w:r><w:rPr><w:rFonts w:ascii="Helvetica" w:hAnsi="Helvetica" w:eastAsia="MS Mincho" w:cs="Arial" \
        w:hint="eastAsia"/></w:rPr><w:t>Report 報告書</w:t></w:r></w:p>
        """

    private func document() throws -> WordDocument {
        try DOCXReader.document(fromParts: Fixtures.parts(body: Self.mixed))
    }

    /// The fonts a line of text is drawn in, character by character.
    private func families(of text: String, in font: UIFont) -> [String] {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        var result = [String](repeating: "", count: (text as NSString).length)
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let drawn = attributes[kCTFontAttributeName] else { continue }
            let family = CTFontCopyFamilyName(drawn as! CTFont) as String
            let range = CTRunGetStringRange(run)
            for index in range.location..<(range.location + range.length) { result[index] = family }
        }
        return result
    }

    @Test("A run's Latin, East Asian and complex script fonts are each read")
    func reads() throws {
        let style = try #require(try document().allParagraphs.first?.inlines.first).format.style
        #expect(style.fontName == "Helvetica")
        #expect(style.eastAsianFontName == "MS Mincho")
        #expect(style.complexScriptFontName == "Arial")
    }

    @Test("A theme's fonts for the document's East Asian language are read, and theme fonts win over named ones")
    func theme() throws {
        let theme = try XMLLite.parse(Data("""
            <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:themeElements><a:fontScheme name="Office">\
            <a:majorFont><a:latin typeface="Calibri Light"/><a:ea typeface=""/><a:cs typeface=""/>\
            <a:font script="Jpan" typeface="游ゴシック Light"/><a:font script="Hans" typeface="等线 Light"/></a:majorFont>\
            <a:minorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/>\
            <a:font script="Jpan" typeface="游明朝"/><a:font script="Hans" typeface="等线"/></a:minorFont>\
            </a:fontScheme></a:themeElements></a:theme>
            """.utf8))
        let language = try XMLLite.parse(Data("""
            <w:themeFontLang xmlns:w="\(Fixtures.w)" w:val="en-US" w:eastAsia="ja-JP"/>
            """.utf8))
        var styles = StyleSheet()
        StyleReader.readThemeFonts(theme, language: language, into: &styles)
        #expect(styles.minorFont == "Calibri")
        #expect(styles.minorEastAsianFont == "游明朝")
        #expect(styles.majorEastAsianFont == "游ゴシック Light")
        #expect(Typography.requestedFamily(RunStyle.minorThemeFont, styles: styles, script: .eastAsian) == "游明朝")

        let rPr = try XMLLite.parse(Data("""
            <w:rPr xmlns:w="\(Fixtures.w)"><w:rFonts w:ascii="Arial" w:asciiTheme="minorHAnsi" w:eastAsiaTheme="majorEastAsia"/></w:rPr>
            """.utf8))
        let style = PropertyReader.runStyle(from: rPr)
        #expect(style.fontName == RunStyle.minorThemeFont)
        #expect(style.eastAsianFontName == RunStyle.majorThemeFont)
    }

    @Test("Japanese text in a run set in a Latin font is drawn in the run's East Asian font")
    func draws() throws {
        let document = try document()
        let style = try #require(document.allParagraphs.first?.inlines.first).format.style
        let font = Typography.font(for: style, styles: document.styles)
        let drawn = families(of: "Re報告", in: font)
        #expect(drawn == ["Helvetica", "Helvetica", "Hiragino Mincho ProN", "Hiragino Mincho ProN"])

        var plain = style
        plain.eastAsianFontName = nil
        #expect(families(of: "報", in: Typography.font(for: plain, styles: document.styles)) != ["Hiragino Mincho ProN"])

        // The text view's own font fixing takes the same font.
        let text = NSMutableAttributedString(string: "Re報告", attributes: [.font: font])
        text.fixAttributes(in: NSRange(location: 0, length: text.length))
        #expect((text.attribute(.font, at: 2, effectiveRange: nil) as? UIFont)?.familyName == "Hiragino Mincho ProN")
    }

    @Test("Complex script size and emphasis follow the script, even in one font")
    func scriptSizes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var document = try DOCXReader.document(from: Data(contentsOf: root.appendingPathComponent("Web/engine/tests/ScriptSizes.docx")))
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let rendered = DocumentRenderer.render(document.body, context: context)
        func font(_ substring: String) throws -> UIFont {
            let range = (rendered.string.string as NSString).range(of: substring)
            try #require(range.location != NSNotFound)
            return try #require(rendered.string.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont)
        }
        let latin = try font("Start")
        let hebrew = try font("שלום")
        #expect(latin.pointSize == 11)
        #expect(latin.fontDescriptor.symbolicTraits.contains(.traitBold))
        #expect(hebrew.pointSize == 20)
        #expect(!hebrew.fontDescriptor.symbolicTraits.contains(.traitBold))
        #expect(hebrew.fontDescriptor.symbolicTraits.contains(.traitItalic))
        #expect(try font("مَرْحَبًا").pointSize == 16)
        let read = AttributedReader.blocks(from: rendered.string, finalParagraph: rendered.finalParagraph, trailingMarkers: [])
        var paragraph = try #require(read.blocks.first?.paragraphs.first)
        #expect(paragraph.inlines.count == 1)
        paragraph.inlines[0].format.style.fontSize = 28
        document.body[0] = .paragraph(paragraph)
        let xml = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(xml.contains("<w:szCs w:val=\"28\""))
        #expect(xml.contains("<w:bCs w:val=\"0\""))
    }

    @Test("Mixed scripts keep the same Word formatting through the editor")
    func mixedFonts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let document = try DOCXReader.document(from: Data(contentsOf: root.appendingPathComponent("Web/engine/tests/ScriptFonts.docx")))
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let rendered = DocumentRenderer.render(document.body, context: context)
        let text = rendered.string
        let index = (text.string as NSString).range(of: "مَرْحَبًا").location
        let font = try #require(text.attribute(.font, at: index, effectiveRange: nil) as? UIFont)
        #expect(font.familyName == "Arial")
        #expect(font.fontDescriptor.symbolicTraits.contains(.traitBold))
        let missing = Typography.fontSubstitutions(in: document).map(\.requested)
        #expect(missing.contains("MissingArabic575"))
        #expect(!missing.contains("Unused575"))
        let read = AttributedReader.blocks(from: text, finalParagraph: rendered.finalParagraph, trailingMarkers: rendered.trailingMarkers)
        let paragraph = try #require(read.blocks.first?.paragraphs.first)
        #expect(paragraph.inlines.count == 1)
        #expect(paragraph.inlines.first?.format.style.complexScriptFontName == "MissingArabic575")
    }

    @Test("A missing East Asian font is reported only where there is East Asian text")
    func reported() throws {
        #expect(Typography.fontSubstitutions(in: try document()).map(\.requested) == ["MS Mincho"])
        let latin = try DOCXReader.document(fromParts: Fixtures.parts(body: Self.mixed.replacingOccurrences(of: " 報告書", with: "")))
        #expect(Typography.fontSubstitutions(in: latin).isEmpty)
    }

    @Test("Choosing a font clears either spelling of the complex script theme")
    func complexTheme() throws {
        for attribute in ["csTheme", "cstheme"] {
            let body = Self.mixed.replacingOccurrences(of: "w:cs=\"Arial\"", with: "w:\(attribute)=\"minorBidi\"")
            var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
            guard case .paragraph(var paragraph) = doc.body[0] else { throw CocoaError(.fileReadCorruptFile) }
            #expect(paragraph.inlines[0].format.style.complexScriptFontName == RunStyle.minorThemeFont)
            paragraph.inlines[0].format.style.setFont("Georgia")
            doc.body[0] = .paragraph(paragraph)
            let xml = Fixtures.text(try Fixtures.written(doc), "word/document.xml")
            #expect(!xml.contains("minorBidi"))
            #expect(xml.contains("w:cs=\"Georgia\""))
        }
    }

    @Test("Choosing a Latin font keeps the East Asian one, and choosing an East Asian font sets it")
    func setting() throws {
        var document = try document()
        func write(_ name: String?) throws -> String {
            guard case .paragraph(var paragraph) = document.body[0] else { return "" }
            paragraph.inlines[0].format.style.setFont(name)
            document.body[0] = .paragraph(paragraph)
            return Fixtures.text(try Fixtures.written(document), "word/document.xml")
        }
        let latin = try write("Georgia")
        #expect(latin.contains("w:ascii=\"Georgia\""))
        #expect(latin.contains("w:hAnsi=\"Georgia\""))
        #expect(latin.contains("w:eastAsia=\"MS Mincho\""))
        #expect(latin.contains("w:hint=\"eastAsia\""))

        let japanese = try write("Hiragino Sans")
        #expect(japanese.contains("w:ascii=\"Hiragino Sans\""))
        #expect(japanese.contains("w:eastAsia=\"Hiragino Sans\""))

        let themed = try write(RunStyle.minorThemeFont)
        #expect(themed.contains("w:asciiTheme=\"minorHAnsi\""))
        #expect(themed.contains("w:eastAsiaTheme=\"minorEastAsia\""))
        #expect(!themed.contains("w:ascii=\""))

        let cleared = try write(nil)
        #expect(!cleared.contains("w:ascii"))
        #expect(!cleared.contains("w:eastAsia=\""))
    }
}
