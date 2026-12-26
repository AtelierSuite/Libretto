import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@MainActor
@Suite("Character and paragraph formatting")
struct FormattingTests {
    @Test func verticalSectionLayout() throws {
        let section = """
        <w:sectPr><w:pgSz w:w="6400" w:h="8000"/><w:pgMar w:top="800" w:left="800" w:right="800" w:bottom="800"/>
        <w:textDirection w:val="tbRl"/></w:sectPr>
        """
        let body = """
        <w:p><w:r><w:rPr><w:sz w:val="32"/></w:rPr><w:t>縦書きの文書</w:t></w:r></w:p>
        <w:p><w:r><w:rPr><w:sz w:val="32"/></w:rPr><w:t>二番目の段落</w:t></w:r></w:p>
        <w:p><w:pPr>\(section)</w:pPr><w:r><w:rPr><w:sz w:val="32"/></w:rPr>
        <w:t>\(String(repeating: "日本語の文章です。", count: 9))</w:t></w:r></w:p>
        <w:p><w:r><w:t>Horizontal</w:t></w:r></w:p>
        """
        let doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let printed = PrintedPages(document: doc)
        #expect(printed.count == 2)
        let page = try #require(printed.image(0, scale: 2))
        let pixels = PageSnapshots.pixels(page)
        func ink(x: Int, y: Int) -> Bool {
            (y..<y + 24).contains { row in
                (x..<x + 24).contains { pixels[4 * (row * page.width + $0)] < 100 }
            }
        }
        #expect(ink(x: 526, y: 84))
        #expect(ink(x: 526, y: 230))
        #expect(ink(x: 470, y: 84))
        #expect(!ink(x: 526, y: 300))
        let controller = DocumentTextController(document: doc, scheme: .light)
        #expect(controller.pageCount == 2)
        let view = controller.textView
        for (index, x, y) in [(0, 230, 4), (1, 230, 19), (7, 201, 4), (14, 173, 4)] {
            let tap = CGPoint(x: x, y: y)
            let position = try #require(view.closestPosition(to: tap))
            let actual = view.offset(from: view.beginningOfDocument, to: position)
            #expect(actual == index)
            let caret = view.caretRect(for: position)
            #expect(caret.width > caret.height)
            #expect(abs(caret.midX - tap.x) < 5 && abs(caret.midY - tap.y) < 8)
        }
        let horizontal = try #require(view.position(from: view.beginningOfDocument, offset: (view.text as NSString).range(of: "Horizontal").location))
        let caret = view.caretRect(for: horizontal)
        #expect(caret.height > caret.width)
        let target = try #require(view.closestPosition(to: CGPoint(x: 230, y: 19)))
        view.selectedTextRange = view.textRange(from: target, to: target)
        view.insertText("新")
        controller.sync(scope: .typing)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: controller.document))
        #expect(saved.allParagraphs.first?.plainText == "縦新書きの文書")
        #expect(saved.allParagraphs.last?.plainText == "Horizontal")
        #expect(saved.allParagraphs[2].section?.textDirection == .down)
        let longBody = body.replacingOccurrences(of: String(repeating: "日本語の文章です。", count: 9),
                                               with: String(repeating: "日本語の文章です。", count: 100))
        let long = try DOCXReader.document(fromParts: Fixtures.parts(body: longBody))
        let pages = PrintedPages(document: long)
        #expect(pages.count >= 5)
        #expect(pages.sizes.last?.width == 612)
        #expect(pages.sizes.dropLast().allSatisfy { $0.width == 320 })
    }

    @Test func wordReflection() throws {
        let body = """
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="64"/><w:b/><w:color w:val="FF0000"/>
        <w14:reflection w14:blurRad="0" w14:stA="75000" w14:stPos="0" w14:endA="0" w14:endPos="100000"
         w14:dist="50800" w14:dir="5400000" w14:fadeDir="5400000" w14:sx="100000" w14:sy="-100000" w14:algn="bl"/>
        </w:rPr><w:t>Mirror</w:t></w:r></w:p>
        """
        let original = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let doc = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let mirror = try #require(doc.allParagraphs.first?.inlines.first?.format.style.reflection)
        #expect(mirror.startAlpha == 0.75 && mirror.endAlpha == 0)
        #expect(mirror.y == 4 && mirror.scaleY == -1 && mirror.fadeAngle == 90)
        let page = try #require(PrintedPages(document: doc).image(0, scale: 2))
        let pixels = PageSnapshots.pixels(page)
        var rows = [Int](repeating: 0, count: page.height)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let row = (i / 4) / page.width
            rows[row] = max(rows[row], Int(pixels[i]) - Int(pixels[i + 1]))
        }
        let solid = try #require(rows.lastIndex(where: { $0 > 230 }))
        let gap = try #require(rows.indices.first(where: { $0 > solid && rows[$0] == 0 }))
        let reflected = try #require(rows.indices.first(where: { $0 > gap && rows[$0] > 100 }))
        try #require(reflected + 25 < rows.count)
        #expect((7...10).contains(reflected - solid))
        #expect(rows[reflected + 3] > rows[reflected + 25])
        let soft = body.replacingOccurrences(of: "blurRad=\"0\"", with: "blurRad=\"50800\"")
        let blurred = try DOCXReader.document(fromParts: Fixtures.parts(body: soft))
        let result = try #require(PrintedPages(document: blurred).image(0, scale: 2))
        let softened = PageSnapshots.pixels(result)
        let offset = (reflected + 4) * page.width * 4
        let ink = stride(from: offset, to: offset + page.width * 4, by: 4).map {
            Int(softened[$0]) - Int(softened[$0 + 1])
        }.max() ?? 0
        #expect(ink > 20 && ink < rows[reflected + 4])
    }

    @Test func wordTextStrokes() throws {
        let body = """
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="64"/><w:b/>
        <w14:textFill><w14:gradFill><w14:gsLst>
        <w14:gs w14:pos="0"><w14:srgbClr w14:val="FF0000"/></w14:gs>
        <w14:gs w14:pos="100000"><w14:srgbClr w14:val="0000FF"/></w14:gs>
        </w14:gsLst><w14:lin w14:ang="0"/></w14:gradFill></w14:textFill>
        <w14:textOutline w14:w="12700"><w14:solidFill><w14:srgbClr w14:val="00FF00"/></w14:solidFill></w14:textOutline>
        </w:rPr><w:t>Gradient</w:t></w:r></w:p>
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="64"/><w:b/>
        <w14:textFill><w14:noFill/></w14:textFill>
        <w14:textOutline w14:w="25400"><w14:gradFill><w14:gsLst>
        <w14:gs w14:pos="0"><w14:srgbClr w14:val="FF00FF"/></w14:gs>
        <w14:gs w14:pos="100000"><w14:srgbClr w14:val="00FFFF"/></w14:gs>
        </w14:gsLst><w14:lin w14:ang="0"/></w14:gradFill></w14:textOutline>
        </w:rPr><w:t>Outlined</w:t></w:r></w:p>
        """
        let original = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let doc = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let page = try #require(PrintedPages(document: doc).image(0, scale: 2))
        let pixels = PageSnapshots.pixels(page)
        var red = 0, blue = 0, green = 0, purple = 0, cyan = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = pixels[i], g = pixels[i + 1], b = pixels[i + 2]
            if r > 160 && b < 95 && g < 80 { red += 1 }
            if b > 160 && r < 95 && g < 80 { blue += 1 }
            if g > 220 && r < 60 && b < 60 { green += 1 }
            if r > 180 && b > 220 && g < 80 { purple += 1 }
            if g > 180 && b > 220 && r < 80 { cyan += 1 }
        }
        #expect(red > 100)
        #expect(blue > 100)
        #expect(green > 100)
        #expect(purple > 100)
        #expect(cyan > 100)
    }

    @Test func wordTextFills() throws {
        let body = """
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="64"/><w:b/>
        <w14:textFill><w14:gradFill><w14:gsLst>
        <w14:gs w14:pos="0"><w14:srgbClr w14:val="FF0000"/></w14:gs>
        <w14:gs w14:pos="100000"><w14:srgbClr w14:val="0000FF"/></w14:gs>
        </w14:gsLst><w14:lin w14:ang="0"/></w14:gradFill></w14:textFill>
        </w:rPr><w:t>Gradient</w:t></w:r></w:p>
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="64"/><w:b/>
        <w14:textFill><w14:solidFill><w14:srgbClr w14:val="00FF00"><w14:alpha w14:val="50000"/></w14:srgbClr></w14:solidFill></w14:textFill>
        <w14:textOutline w14:w="12700"><w14:solidFill><w14:srgbClr w14:val="FF00FF"/></w14:solidFill></w14:textOutline>
        </w:rPr><w:t>Outlined</w:t></w:r></w:p>
        """
        let original = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let doc = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let styles = doc.allParagraphs.compactMap { $0.inlines.first?.format.style }
        try #require(styles.count == 2)
        #expect(styles[0].textGradient?.stops.map(\.colorHex) == ["FF0000", "0000FF"])
        #expect(styles[1].fillAlpha == 0.5)
        #expect(styles[1].textStroke?.width == 1)
        let page = try #require(PrintedPages(document: doc).image(0, scale: 2))
        let pixels = PageSnapshots.pixels(page)
        var red = 0, blue = 0, green = 0, purple = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = pixels[i], g = pixels[i + 1], b = pixels[i + 2]
            if r > 160 && b < 95 && g < 80 { red += 1 }
            if b > 160 && r < 95 && g < 80 { blue += 1 }
            if g > 230 && (110...145).contains(r) && (110...145).contains(b) { green += 1 }
            if r > 220 && b > 220 && g < 60 { purple += 1 }
        }
        #expect(red > 100)
        #expect(blue > 100)
        #expect(green > 100)
        #expect(purple > 100)
    }

    @Test func wordTextEffects() throws {
        let body = """
        <w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/word">
        <w:r><w:rPr><w:sz w:val="56"/><w:shadow/>
        <w14:shadow w14:blurRad="25400" w14:dist="101600" w14:dir="0">
        <w14:srgbClr w14:val="FF0000"><w14:alpha w14:val="80000"/></w14:srgbClr></w14:shadow>
        <w14:glow w14:rad="63500"><w14:srgbClr w14:val="0000FF"/></w14:glow>
        </w:rPr><w:t>Effects</w:t></w:r>
        <w:r><w:rPr><w:shadow/></w:rPr><w:t>Legacy</w:t></w:r></w:p>
        """
        let original = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let doc = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let runs = try #require(doc.allParagraphs.first?.inlines)
        let style = try #require(runs.first?.format.style)
        #expect(style.textGlow == ShapeGlow(radius: 5, colorHex: "0000FF"))
        #expect(style.textShadow == ShapeShadow(blur: 2, distance: 8, direction: 0, colorHex: "FF0000", alpha: 0.8))
        #expect(runs.last?.format.style.shadow == true)
        let page = try #require(PrintedPages(document: doc).image(0, scale: 2))
        let pixels = PageSnapshots.pixels(page)
        var red = 0, blue = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if Int(pixels[i]) > Int(pixels[i + 2]) + 40 { red += 1 }
            if Int(pixels[i + 2]) > Int(pixels[i]) + 40 { blue += 1 }
        }
        #expect(red > 100)
        #expect(blue > 100)
    }

    @Test func fittedRuns() throws {
        let body = """
        <w:p><w:r><w:rPr><w:fitText w:val="1800" w:id="12"/></w:rPr><w:t>Alpha</w:t></w:r>
        <w:r><w:rPr><w:b/><w:fitText w:val="1800" w:id="12"/></w:rPr><w:t>Beta</w:t></w:r>
        <w:r><w:rPr><w:fitText w:val="600" w:id="13"/></w:rPr><w:t>Condensed</w:t></w:r></w:p>
        <w:p><w:r><w:rPr><w:w w:val="150%"/></w:rPr><w:t>Sample</w:t></w:r>
        <w:r><w:rPr><w:w w:val="100"/></w:rPr><w:t>Sample</w:t></w:r></w:p>
        """
        let original = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let doc = try DOCXReader.document(from: DOCXWriter.data(from: original))
        let context = RenderContext(document: doc, scheme: .light, images: ImageStore())
        let paragraphs = doc.allParagraphs
        try #require(paragraphs.count == 2)
        let first = DocumentRenderer.render(paragraphs[0], label: nil, context: context, withMark: false).0
        let second = DocumentRenderer.render(paragraphs[1], label: nil, context: context, withMark: false).0
        func width(_ text: NSAttributedString, _ start: Int, _ length: Int) -> CGFloat {
            text.attributedSubstring(from: NSRange(location: start, length: length)).size().width
        }
        #expect(abs(width(first, 0, 9) - 90) < 2)
        #expect(abs(width(first, 9, 9) - 30) < 2)
        #expect(abs(width(second, 0, 6) / width(second, 6, 6) - 1.5) < 0.05)
    }

    @Test func characterBorders() throws {
        let body = """
        <w:p><w:r><w:t xml:space="preserve">Before </w:t></w:r>
        <w:r><w:rPr><w:bdr w:val="single" w:sz="16" w:space="2" w:color="FF0000"/></w:rPr><w:t>Alpha</w:t></w:r>
        <w:r><w:rPr><w:b/><w:bdr w:val="single" w:sz="16" w:space="2" w:color="FF0000"/></w:rPr><w:t>Beta</w:t></w:r>
        <w:r><w:t xml:space="preserve"> After</w:t></w:r></w:p>
        <w:p><w:pPr><w:spacing w:before="360"/></w:pPr>
        <w:r><w:rPr><w:bdr w:val="double" w:sz="8" w:space="1" w:color="0000FF"/></w:rPr>
        <w:t>Long border across words that should wrap onto several lines in a narrow document column.</w:t></w:r></w:p>
        """
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        doc.pageSetup.width = 6400
        doc.pageSetup.height = 8000
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: doc))
        let runs = try #require(saved.allParagraphs.first?.inlines)
        try #require(runs.count == 4)
        let line = BorderLine(style: "single", size: 16, colorHex: "FF0000", space: 2)
        #expect(runs.map(\.format.style.characterBorder) == [nil, line, line, nil])
        let off = try XMLLite.parse(Data(#"<rPr><bdr val="nil"/></rPr>"#.utf8))
        let resolved = RunStyle(characterBorder: line).merged(with: PropertyReader.runStyle(from: off))
        #expect(resolved.characterBorder?.style == "none")
        let page = try #require(PrintedPages(document: saved).image(0, scale: 3))
        let pixels = PageSnapshots.pixels(page)
        var redColumns: [Int: Int] = [:], blueRows: [Int: Int] = [:]
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 1] < 80 {
            if pixels[i] > 190, pixels[i + 2] < 80 { redColumns[(i / 4) % page.width, default: 0] += 1 }
            if pixels[i + 2] > 190, pixels[i] < 80 { blueRows[(i / 4) / page.width, default: 0] += 1 }
        }
        let edges = redColumns.keys.filter { redColumns[$0, default: 0] > 25 }.sorted()
        let sides = edges.filter { !edges.contains($0 - 1) }
        #expect(sides.count == 2)
        let horizontal = blueRows.keys.filter { blueRows[$0, default: 0] > 100 }
        let strokes = horizontal.filter { !horizontal.contains($0 - 1) }.sorted()
        try #require(strokes.count >= 8)
        for index in stride(from: 0, through: strokes.count - 4, by: 4) {
            #expect(strokes[index + 2] - strokes[index + 1] > 30)
        }
    }

    @Test func themedText() throws {
        let body = """
        <w:p><w:pPr><w:shd w:val="clear" w:themeFill="accent3" w:themeFillTint="33" w:fill="EEEEEE"/></w:pPr>
        <w:r><w:rPr><w:color w:val="111111" w:themeColor="accent1" w:themeTint="80"/>
        <w:u w:val="single" w:themeColor="accent3" w:themeShade="80" w:color="AAAAAA"/></w:rPr><w:t>Mapped</w:t></w:r>
        <w:r><w:rPr><w:color w:val="111111" w:themeColor="text1"/></w:rPr><w:t>System</w:t></w:r>
        <w:r><w:rPr><w:color w:val="ABCDEF" w:themeColor="accent6"/></w:rPr><w:t>Fallback</w:t></w:r>
        <w:r><w:rPr><w:color w:val="333333"/><w14:textFill><w14:solidFill><w14:schemeClr w14:val="accent3"/></w14:solidFill></w14:textFill></w:rPr><w:t>Solid</w:t></w:r></w:p>
        """
        let theme = """
        <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Test"><a:themeElements><a:clrScheme name="Palette">
        <a:dk1><a:sysClr val="windowText" lastClr="123456"/></a:dk1><a:lt1><a:srgbClr val="FFFFFF"/></a:lt1>
        <a:accent1><a:srgbClr val="008000"/></a:accent1><a:accent2><a:srgbClr val="FF0000"/></a:accent2>
        <a:accent3><a:srgbClr val="0000FF"/></a:accent3>
        </a:clrScheme></a:themeElements></a:theme>
        """
        var parts = Fixtures.parts(body: body, settings: #"<w:clrSchemeMapping w:accent1="accent2" w:t1="dark1"/>"#)
        let path = "word/_rels/document.xml.rels"
        let link = #"<Relationship Id="palette" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="theme/palette.xml"/>"#
        parts[path] = Data(Fixtures.text(parts, path).replacingOccurrences(of: "</Relationships>", with: link + "</Relationships>").utf8)
        parts["word/theme/palette.xml"] = Data(theme.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        guard case .paragraph(var paragraph) = document.body.first else { Issue.record("Missing paragraph"); return }
        #expect(paragraph.inlines.map(\.format.style.colorHex) == ["FF7F7F", "123456", "ABCDEF", "0000FF"])
        #expect(paragraph.properties.shadingHex == "CCCCFF")
        #expect(paragraph.inlines.first?.format.style.underlineColorHex == "000080")
        paragraph.inlines[0].format.style.underlineStyle = "double"
        paragraph.inlines[3].format.style.colorHex = "005599"
        document.body[0] = .paragraph(paragraph)
        let saved = try Fixtures.written(document)
        let xml = Fixtures.text(saved, "word/document.xml")
        #expect(xml.contains("themeTint=\"80\"") && xml.contains("themeShade=\"80\""))
        #expect(xml.contains("111111") && !xml.contains("textFill"))
        let reopened = try DOCXReader.document(fromParts: saved)
        let runs = try #require(reopened.allParagraphs.first?.inlines)
        #expect(runs[0].format.style.underlineColorHex == "000080")
        #expect(runs[3].format.style.colorHex == "005599")
    }

    @Test func openTypeFeatures() throws {
        let xml = """
        <w:p><w:r><w:rPr>
        <w14:ligatures w14:val="none"/><w14:numForm w14:val="lining"/><w14:numSpacing w14:val="tabular"/>
        <w14:stylisticSets><w14:styleSet w14:id="2" w14:val="0"/><w14:styleSet w14:id="21"/></w14:stylisticSets><w14:cntxtAlts w14:val="0"/>
        </w:rPr><w:t>office 123</w:t></w:r></w:p>
        """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: xml))
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let style = try #require(saved.allParagraphs.first?.inlines.first?.format.style)
        let base = RunStyle(fontFeatures: ["ss02": true, "ss20": true, "liga": true, "pnum": true])
        let resolved = base.merged(with: style)
        #expect(resolved.fontFeatures["ss20"] == true && resolved.fontFeatures["ss02"] == false)
        #expect(resolved.fontFeatures["ss21"] == nil && resolved.fontFeatures["liga"] == false)
        #expect(resolved.fontFeatures["calt"] == false && resolved.fontFeatures["lnum"] == true)
        #expect(resolved.fontFeatures["pnum"] == false && resolved.fontFeatures["tnum"] == true)
        let font = Typography.font(for: RunStyle(fontSize: 64, fontFeatures: ["tnum": true]), styles: saved.styles)
        let one = ("111111" as NSString).size(withAttributes: [.font: font]).width
        let eight = ("888888" as NSString).size(withAttributes: [.font: font]).width
        #expect(abs(one - eight) < 0.1)
    }

    @Test("Hidden text is left off the page until shown, then dotted underneath, and Hidden turns on and off")
    func showingAndSettingHiddenText() throws {
        var style = RunStyle()
        style.isHidden = true
        var context = RenderContext(document: WordDocument(), scheme: .light, images: ImageStore())
        #expect(Typography.runAttributes(style, paragraph: ParagraphProperties(), hyperlink: nil, context: context)[.librettoHidden] != nil)
        context.showsHiddenText = true
        let shown = Typography.runAttributes(style, paragraph: ParagraphProperties(), hyperlink: nil, context: context)
        #expect(shown[.librettoHidden] == nil)
        #expect(shown[.underlineStyle] as? Int == NSUnderlineStyle([.single, .patternDot]).rawValue)

        let (controller, state, latest) = makeController(text: "Keep secret")
        controller.textView.selectedRange = NSRange(location: 5, length: 6)
        controller.setFlag(\.isHidden, to: true)
        #expect(latest()?.allParagraphs.first?.inlines.contains { $0.format.style.isHidden == true } == true)
        #expect(latest()?.wordCount == 1)
        controller.textView.selectedRange = NSRange(location: 5, length: 6)
        #expect(state.selectionFormat.isHidden)
        controller.setFlag(\.isHidden, to: false)
        #expect(latest()?.allParagraphs.first?.inlines.allSatisfy { $0.format.style.isHidden != true } == true)
        controller.showsHiddenText = true
        #expect(controller.context.showsHiddenText)
    }

    @Test("A run's underline colour, shading and character scale are read and drawn")
    func underlineColourShadingAndScale() throws {
        let rPr = try XMLLite.parse(Data("<rPr><u val=\"wave\" color=\"FF0000\"/><shd val=\"clear\" color=\"auto\" fill=\"FFE599\"/><w val=\"150\"/></rPr>".utf8))
        let style = PropertyReader.runStyle(from: rPr)
        #expect(style.underlineColorHex == "FF0000")
        #expect(style.shadingHex == "FFE599")
        #expect(style.characterScale == 150)
        let context = RenderContext(document: WordDocument(), scheme: .light, images: ImageStore())
        let attributes = Typography.runAttributes(style, paragraph: ParagraphProperties(), hyperlink: nil, context: context)
        #expect((attributes[.underlineColor] as? UIColor) != nil)
        #expect(attributes[.backgroundColor] != nil)
        #expect(abs((attributes[.expansion] as? Double ?? 0) - log(1.5)) < 0.001)

        // Shading on a paragraph's last run stops at its text rather than running on to the margin.
        var shaded = Paragraph(text: "Shaded")
        shaded.inlines[0].format.style.shadingHex = "FFE599"
        let rendered = DocumentRenderer.render([.paragraph(shaded), .paragraph(Paragraph(text: "Next"))], context: context, finalSection: PageSetup())
        #expect(rendered.string.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        #expect(rendered.string.attribute(.backgroundColor, at: 6, effectiveRange: nil) == nil)
    }

    private func makeController(text: String) -> (DocumentTextController, EditorState, () -> WordDocument?) {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: text))]
        let controller = DocumentTextController(document: document, scheme: .light)
        let state = EditorState()
        controller.state = state
        state.controller = controller
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        return (controller, state, { latest })
    }

    private func firstParagraph(_ document: WordDocument?) -> Paragraph? {
        guard case .paragraph(let paragraph)? = document?.body.first else { return nil }
        return paragraph
    }

    private func xml(_ document: WordDocument) throws -> String {
        String(decoding: try ZipArchive.entries(in: DOCXWriter.data(from: document))["word/document.xml"]!, as: UTF8.self)
    }

    @Test("Underline kinds, effects, spacing and position are written and read back")
    func effects() throws {
        let (controller, state, latest) = makeController(text: "Fine print")
        controller.textView.selectedRange = NSRange(location: 0, length: 4)
        controller.setUnderline("double")
        controller.setFlag(\.smallCaps, to: true)
        controller.setFlag(\.isDoubleStruckThrough, to: true)
        controller.setFlag(\.outline, to: true)
        controller.setCharacterSpacing(30)
        controller.setPosition(-4)
        #expect(state.selectionFormat.underlineKind == "double")
        #expect(state.selectionFormat.smallCaps)

        let document = try #require(latest())
        let style = try #require(firstParagraph(document)?.inlines.first?.format.style)
        #expect(style.underline == true && style.underlineStyle == "double")
        let written = try xml(document)
        #expect(written.contains("<w:rPr><w:smallCaps/><w:dstrike/><w:outline/><w:spacing w:val=\"30\"/><w:position w:val=\"-4\"/><w:u w:val=\"double\"/></w:rPr>"))

        let reread = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(firstParagraph(reread)?.inlines.first?.format.style == style)

        controller.setUnderline("none")
        #expect(firstParagraph(latest())?.inlines.first?.format.style.underline == nil)
    }

    @Test("Page breaking settings, borders, shading and tab stops are written and read back")
    func paragraphSettings() throws {
        let (controller, state, latest) = makeController(text: "Total\t12.5")
        controller.setParagraphFlag(\.keepNext, true)
        controller.setParagraphFlag(\.widowControl, true)
        let line = BorderLine(style: "double", size: 6, colorHex: "FF0000", space: 4)
        controller.setBorders(ParagraphBorders(top: line, bottom: line))
        controller.setShading("FFEEEEEE")
        controller.setTabStops([TabStop(position: 4320, alignment: .decimal, leader: "dot")])
        #expect(state.selectionFormat.keepNext)
        #expect(state.selectionFormat.tabStops.first?.leader == "dot")

        let document = try #require(latest())
        let written = try xml(document)
        #expect(written.contains("<w:keepNext/><w:widowControl/><w:pBdr>"))
        #expect(written.contains("<w:top w:color=\"FF0000\" w:space=\"4\" w:sz=\"6\" w:val=\"double\"/>"))
        #expect(written.contains("<w:shd w:color=\"auto\" w:fill=\"EEEEEE\" w:val=\"clear\"/>"))
        #expect(written.contains("<w:tabs><w:tab w:leader=\"dot\" w:pos=\"4320\" w:val=\"decimal\"/></w:tabs>"))

        let reread = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(firstParagraph(reread)?.properties == firstParagraph(document)?.properties)
        let paragraphStyle = controller.textView.textStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
            as? NSParagraphStyle
        #expect(paragraphStyle?.tabStops.first?.location == 216)
    }

    @Test("Tabs past a paragraph's own stops fall at the document's default interval")
    func defaultTabStop() throws {
        let body = "<w:p><w:r><w:t xml:space=\"preserve\">a\tb\tc</w:t></w:r></w:p>"
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body, settings: "<w:defaultTabStop w:val=\"567\"/>"))
        #expect(document.defaultTabStop == 567)
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let style = Typography.paragraphStyle(ParagraphProperties(), context: context, isListItem: false)
        #expect(abs(style.defaultTabInterval - 28.35) < 0.001)

        let plain = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        #expect(RenderContext(document: plain, scheme: .light, images: ImageStore()).defaultTabInterval == 36)
    }

    @Test("Paragraphs of a style with contextual spacing drop the space between each other")
    func contextualSpacing() throws {
        var document = WordDocument()
        document.body = [
            .paragraph(Paragraph(text: "Intro")),
            .paragraph(Paragraph(text: "One", styleID: "ListParagraph")),
            .paragraph(Paragraph(text: "Two", styleID: "ListParagraph")),
            .paragraph(Paragraph(text: "Three", styleID: "ListParagraph")),
            .paragraph(Paragraph(text: "After")),
        ]
        let resolved = document.styles.resolvedParagraphProperties(ParagraphProperties(styleID: "ListParagraph"))
        #expect(resolved.contextualSpacing == true)
        let after = CGFloat(resolved.spacingAfter ?? 0) / 20
        #expect(after > 0)

        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let storage = NSMutableAttributedString(attributedString: DocumentRenderer.render(document.body, context: context).string)
        func spacing(_ text: String) -> (before: CGFloat, after: CGFloat) {
            let location = (storage.string as NSString).range(of: text).location
            let style = storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle
            return (style?.paragraphSpacingBefore ?? -1, style?.paragraphSpacing ?? -1)
        }
        #expect(spacing("Intro").after == after)
        #expect(spacing("One").after == 0)
        #expect(spacing("Two").after == 0)
        #expect(spacing("Three").after == after)

        // Restyling the last item as body text gives the one before it its space back.
        let three = (storage.string as NSString).range(of: "Three")
        storage.addAttribute(.librettoParagraph, value: ParagraphBox(Paragraph(text: "Three")), range: NSRange(location: three.location, length: 6))
        DocumentRenderer.restyle(storage, paragraphsIn: three, finalParagraph: Paragraph(text: "After"), context: context)
        #expect(spacing("Two").after == after)
    }

    @Test("Contextual spacing is read and written back")
    func contextualSpacingRoundTrip() throws {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: "Item"))]
        guard case .paragraph(var paragraph) = document.body[0] else {
            Issue.record("not the block expected")
            return
        }
        paragraph.properties.contextualSpacing = true
        document.body[0] = .paragraph(paragraph)
        let reread = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(try xml(document).contains("<w:contextualSpacing/>"))
        guard case .paragraph(let read) = reread.body.first else { Issue.record("No paragraph"); return }
        #expect(read.properties.contextualSpacing == true)
    }

    @Test("Hidden text is read, kept, takes no room on the page and is left out of the word count")
    func hiddenText() throws {
        let body = """
            <w:p><w:r><w:t xml:space="preserve">Shown </w:t></w:r>\
            <w:r><w:rPr><w:vanish/></w:rPr><w:t xml:space="preserve">secret words here </w:t></w:r>\
            <w:r><w:t>end</w:t></w:r></w:p>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .paragraph(let paragraph) = document.body.first else { Issue.record("No paragraph"); return }
        #expect(paragraph.inlines.map(\.format.style.isHidden) == [nil, true, nil])
        #expect(document.wordCount == 2)

        let visible = try DOCXReader.document(fromParts: Fixtures.parts(
            body: "<w:p><w:r><w:t xml:space=\"preserve\">Shown end</w:t></w:r></w:p>"
        ))
        let laid = WordSpacingTests.layOut(document)
        let plain = WordSpacingTests.layOut(visible)
        func endX(_ laid: WordSpacingTests.Laid) -> CGFloat {
            let location = (laid.storage.string as NSString).range(of: "end").location
            return laid.layoutManager.location(forGlyphAt: laid.layoutManager.glyphIndexForCharacter(at: location)).x
        }
        #expect(abs(endX(laid) - endX(plain)) < 0.5)

        #expect(Fixtures.text(try Fixtures.written(document), "word/document.xml").contains("<w:vanish/>"))

        // In a table cell too.
        let cell = TableCell(blocks: [document.body[0]])
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        #expect(TableRenderer.cellText(cell, context: context).string == "Shown end")
    }

    @Test("A style's tab stop the paragraph does without is cleared")
    func clearsStyleTabs() {
        let style = ParagraphProperties(tabStops: [TabStop(position: 720), TabStop(position: 1440)])
        let own = ParagraphProperties(tabStops: [TabStop(position: 720, alignment: .clear), TabStop(position: 2160, alignment: .right)])
        #expect(style.merged(with: own).tabStops == [TabStop(position: 1440), TabStop(position: 2160, alignment: .right)])
    }

    @Test("A heading kept with the next paragraph goes over to the next page with it")
    func keepsWithNext() throws {
        func pages(filler count: Int, keep: Bool) -> (heading: Int, body: Int) {
            var document = WordDocument()
            var heading = Paragraph(text: "Heading")
            heading.properties.keepNext = keep
            document.body = (0..<count).map { Block.paragraph(Paragraph(text: "Line \($0)")) }
                + [.paragraph(heading), .paragraph(Paragraph(text: "Body after the heading."))]
            let controller = DocumentTextController(document: document, scheme: .light)
            let layout = controller.layoutManager
            let text = controller.textView.textStorage.string as NSString
            func page(of string: String) -> Int {
                let glyph = layout.glyphIndexForCharacter(at: text.range(of: string).location)
                return controller.geometry.page(containing: layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).midY)
            }
            return (page(of: "Heading"), page(of: "Body after"))
        }
        // Enough lines that, left to itself, the heading ends the first page, alone.
        let count = try #require((20..<80).first { pages(filler: $0, keep: false) == (0, 1) })
        #expect(pages(filler: count, keep: true) == (1, 1))
    }

    @Test("A drop cap is a paragraph of its own, which the next one's first lines go around")
    func dropCap() throws {
        let long = String(repeating: "Once upon a time there was a story that ran on for line after line. ", count: 6)
        let (controller, state, latest) = makeController(text: long)
        controller.textView.selectedRange = NSRange(location: 10, length: 0)
        controller.setDropCap(DropCap(inMargin: false, lines: 3))
        #expect(state.selectionFormat.dropCap == nil)

        let document = try #require(latest())
        guard case .paragraph(let letter) = document.body[0], case .paragraph(let rest) = document.body[1] else {
            Issue.record("expected two paragraphs")
            return
        }
        #expect(letter.plainText == "O")
        #expect(letter.properties.dropCap == DropCap(inMargin: false, lines: 3))
        #expect(rest.plainText.hasPrefix("nce upon"))
        #expect(try xml(document).contains("<w:framePr w:dropCap=\"drop\" w:hAnchor=\"text\" w:lines=\"3\""))

        let layout = controller.layoutManager
        let cap = try #require(layout.dropCaps.first)
        let exclusion = try #require(cap.exclusion)
        // The first lines start past the letter; the fourth is back at the margin.
        let lines = (0..<4).map { index -> CGRect in
            var rects: [CGRect] = []
            layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { rect, used, _, _, _ in
                if rect.height > 1 { rects.append(used) }
            }
            return rects[index]
        }
        #expect(lines[0].minX >= exclusion.maxX - 1)
        #expect(lines[2].minX >= exclusion.maxX - 1)
        #expect(lines[3].minX < 1)

        // Taking it away sets the letter back into its paragraph.
        controller.textView.selectedRange = NSRange(location: 5, length: 0)
        controller.setDropCap(nil)
        let restored = try #require(latest())
        #expect(restored.body.count == 1)
        guard case .paragraph(let whole) = restored.body[0] else {
            Issue.record("not the block expected")
            return
        }
        #expect(whole.plainText == long)
    }

    private func labels(_ document: WordDocument) -> [String] {
        var labeler = ListLabeler(context: RenderContext(document: document, scheme: .light, images: ImageStore()))
        return document.body.compactMap { block in
            guard case .paragraph(let paragraph) = block else { return nil }
            return labeler.label(for: paragraph.properties)?.text
        }
    }

    @Test("Lists take a preset's numbering, start over where asked, and carry on another list's")
    func lists() throws {
        var document = WordDocument()
        document.body = ["One", "Two", "Three", "Aside", "Four"].map { .paragraph(Paragraph(text: $0)) }
        let controller = DocumentTextController(document: document, scheme: .light)
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        controller.textView.selectedRange = NSRange(location: 0, length: 13)
        controller.applyListPreset(.upperRoman)
        #expect(labels(try #require(latest)) == ["I.", "II.", "III."])

        controller.textView.selectedRange = NSRange(location: 8, length: 0)
        controller.restartNumbering(at: 5)
        #expect(labels(try #require(latest)) == ["I.", "II.", "V."])

        // "Four", in a list of its own, carries on the first.
        controller.textView.selectedRange = NSRange(location: 21, length: 0)
        controller.applyListPreset(.decimal)
        controller.continueNumbering()
        let continued = try #require(latest)
        #expect(labels(continued) == ["I.", "II.", "V.", "VI."])

        let parts = try ZipArchive.entries(in: DOCXWriter.data(from: continued))
        let numbering = String(decoding: try #require(parts["word/numbering.xml"]), as: UTF8.self)
        #expect(numbering.contains("<w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"5\"/></w:lvlOverride>"))
        #expect(labels(try DOCXReader.document(fromParts: parts)) == ["I.", "II.", "V.", "VI."])
        #expect(ListPreset.legal.sample == "1.  1.1.  1.1.1.")
    }

    @Test("A changed style has only what changed patched into its definition")
    func modifiesStyle() throws {
        let document = try Fixtures.document()
        let controller = DocumentTextController(document: document, scheme: .light)
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        controller.modifyStyle("Heading1") { style in
            style.runStyle.colorHex = "C00000"
            style.runStyle.fontSize = 40
        }
        let changed = try #require(latest)
        let styles = String(decoding: try #require(try Fixtures.written(changed)["word/styles.xml"]), as: UTF8.self)
        #expect(styles.contains("<w:pPr><w:keepNext/><w:outlineLvl w:val=\"0\"/></w:pPr><w:rPr><w:b/><w:color w:val=\"C00000\"/><w:sz w:val=\"40\"/><w:szCs w:val=\"40\"/></w:rPr>"))
        let reread = try DOCXReader.document(fromParts: try Fixtures.written(changed))
        #expect(reread.styles.resolvedRunStyle(RunStyle(), paragraphStyleID: "Heading1").colorHex == "C00000")
    }

    @Test("A style made from the selection takes on its formatting, and its paragraph goes in it")
    func createsStyle() throws {
        let (controller, _, latest) = makeController(text: "Pull quote")
        controller.setAlignment(.center)
        controller.textView.selectedRange = NSRange(location: 0, length: 10)
        controller.toggleItalic()
        controller.textView.selectedRange = NSRange(location: 3, length: 0)
        let id = controller.createStyleFromSelection(name: "Pull Quote")
        #expect(id == "PullQuote")

        let document = try #require(latest())
        let paragraph = try #require(firstParagraph(document))
        #expect(paragraph.properties.styleID == "PullQuote")
        #expect(paragraph.properties.alignment == nil)
        #expect(document.styles.resolvedParagraphProperties(paragraph.properties).alignment == .center)
        #expect(document.styles.styles["PullQuote"]?.runStyle.isItalic == true)

        let parts = try Fixtures.written(document)
        let styles = String(decoding: try #require(parts["word/styles.xml"]), as: UTF8.self)
        #expect(styles.contains("w:customStyle=\"1\" w:styleId=\"PullQuote\" w:type=\"paragraph\"><w:name w:val=\"Pull Quote\"/><w:basedOn w:val=\"Normal\"/><w:qFormat/><w:pPr><w:jc w:val=\"center\"/></w:pPr><w:rPr><w:i/><w:iCs/></w:rPr>"))
        let reread = try DOCXReader.document(fromParts: parts)
        #expect(reread.styles.offeredParagraphStyles(using: []).contains { $0.id == "PullQuote" })
    }

    @Test("Text in capitals is drawn with capital glyphs, and keeps its letters")
    func allCaps() throws {
        let (controller, _, latest) = makeController(text: "abc")
        controller.textView.selectedRange = NSRange(location: 0, length: 3)
        controller.setFlag(\.allCaps, to: true)
        #expect(firstParagraph(latest())?.plainText == "abc")

        let layout = controller.layoutManager
        layout.ensureLayout(for: layout.textContainers[0])
        let font = try #require(controller.textView.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        var capital: UniChar = 0x41
        var expected = CGGlyph()
        _ = CTFontGetGlyphsForCharacters(font as CTFont, &capital, &expected, 1)
        #expect(layout.cgGlyph(at: 0) == expected)
    }
}
