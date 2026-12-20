import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@MainActor
@Suite("Pictures")
struct PictureTests {
    private func makeController() -> (DocumentTextController, () -> WordDocument?) {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: String(repeating: "Words flow around the picture beside them. ", count: 12)))]
        let controller = DocumentTextController(document: document, scheme: .light)
        let state = EditorState()
        controller.state = state
        state.controller = controller
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        return (controller, { latest })
    }

    private func png(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    @Test("A picture floats where it is put, cropped and sized, with text going round it")
    func floats() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 200, height: 100))
        controller.textView.selectedRange = NSRange(location: 0, length: 1)
        #expect(controller.selectedImage != nil)
        controller.updateSelectedImage { picture in
            picture.wrap = .square
            picture.alignment = .trailing
            picture.width = 100
            picture.height = 50
            picture.crop.left = 0.2
        }

        let document = try #require(latest())
        guard case .image(let picture)? = document.allParagraphs.first?.inlines.first?.content else {
            Issue.record("the picture went missing")
            return
        }
        #expect(picture.isEdited)
        let xml = Fixtures.text(try Fixtures.written(document), "word/document.xml")
        #expect(xml.contains("<wp:anchor "))
        #expect(xml.contains("<wp:positionH relativeFrom=\"margin\"><wp:align>right</wp:align></wp:positionH>"))
        #expect(xml.contains("<wp:wrapSquare wrapText=\"bothSides\"/>"))
        #expect(xml.contains("<a:srcRect l=\"20000\"/>"))
        #expect(xml.contains("<wp:extent cx=\"1270000\" cy=\"635000\"/>"))

        let reread = try DOCXReader.document(fromParts: try Fixtures.written(document))
        guard case .image(let back)? = reread.allParagraphs.first?.inlines.first?.content else { return }
        #expect(back.wrap == .square)
        #expect(back.alignment == .trailing)
        #expect(abs(back.crop.left - 0.2) < 0.001)

        // Set at the right margin, and the first lines stop short of it.
        let layout = controller.layoutManager
        let placed = try #require(layout.placedFloats.first)
        #expect(abs(placed.frame.maxX - controller.geometry.contentWidth) < 1)
        let firstLine = layout.lineFragmentUsedRect(forGlyphAt: 1, effectiveRange: nil)
        #expect(firstLine.maxX <= placed.frame.minX)
    }

    @Test("A picture in line keeps to the line, and goes back in line from floating")
    func backInLine() throws {
        let (controller, latest) = makeController()
        controller.insertImage(png(width: 40, height: 40))
        controller.textView.selectedRange = NSRange(location: controller.textView.selectedRange.location - 1, length: 1)
        controller.updateSelectedImage { $0.wrap = .behindText }
        controller.updateSelectedImage { $0.wrap = .inline }
        let xml = Fixtures.text(try Fixtures.written(try #require(latest())), "word/document.xml")
        #expect(xml.contains("<wp:inline "))
        #expect(controller.layoutManager.placedFloats.isEmpty)
    }

    private func anchor(_ attributes: String, wrap: String) throws -> XMLElement {
        try XMLLite.parse(Data("""
            <wp:anchor xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" \
            behindDoc="0"\(attributes)><wp:extent cx="1270000" cy="635000"/>\(wrap)</wp:anchor>
            """.utf8))
    }

    @Test("A picture's turn, flips and alt text are read, and it is drawn turned within its frame")
    func turnedAndFlipped() throws {
        let drawing = """
            <w:p><w:r><w:drawing><wp:inline><wp:extent cx="1270000" cy="635000"/><wp:docPr id="1" name="P" descr="A chart"/>\
            <a:graphic><a:graphicData><pic:pic><pic:blipFill><a:blip r:embed="rIdMissing"/></pic:blipFill>\
            <pic:spPr><a:xfrm rot="900000" flipH="1"><a:off x="0" y="0"/><a:ext cx="1270000" cy="635000"/></a:xfrm></pic:spPr>\
            </pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>\
            <w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: drawing))
        let image = try #require(document.allParagraphs.flatMap(\.inlines).compactMap { inline -> InlineImage? in
            if case .image(let image) = inline.content { return image } else { return nil }
        }.first)
        #expect(image.rotation == 15)
        #expect(image.flipsHorizontally && !image.flipsVertically)
        #expect(image.altText == "A chart")
        var edited = image
        edited.isDecorative = true
        edited.altText = "Updated & checked"
        edited.rotation = -30
        edited.flipsHorizontally = false
        edited.flipsVertically = true
        let xml = DrawingWriter.xml(for: edited, id: 1)
        let body = """
            <w:p xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
                 xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                 xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><w:r>\(xml)</w:r></w:p>
            """
        let reopened = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .image(var result) = reopened.allParagraphs.first?.inlines.first?.content else {
            Issue.record("Missing edited picture")
            return
        }
        #expect(result.rotation == -30)
        #expect(!result.flipsHorizontally && result.flipsVertically)
        #expect(result.isDecorative)
        #expect(result.altText == "Updated & checked")
        #expect(result.accessibleDescription == nil)
        result.isDecorative = false
        let cleared = DrawingWriter.xml(for: result, id: 1)
        #expect(cleared.contains("decorative"))
        #expect(cleared.contains("val=\"0\""))
        #expect(result.accessibleDescription == "Updated & checked")
    }

    @Test("Picture inspector updates the attachment label and keeps decorative descriptions on save")
    func pictureInspector() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 140, height: 80))
        var doc = try #require(latest())
        func field(_ key: String) throws -> String {
            try #require(doc.pictureFields.first { $0.id.hasSuffix("/" + key) }?.id)
        }
        let alt = try field("alt")
        let angle = try field("rotation")
        let flag = try field("decorative")
        #expect(doc.editInspectorField(alt, value: "River & bridge") == true)
        #expect(doc.editInspectorField(angle, value: "NaN") == false)
        #expect(doc.editInspectorField(angle, value: "30") == true)
        let editor = DocumentTextController(document: doc, scheme: .light)
        let attachment = try #require(editor.storage.attribute(.attachment, at: 0, effectiveRange: nil) as? ImageAttachment)
        #expect(attachment.accessibilityLabel == "River & bridge")
        #expect(doc.editInspectorField(flag, value: "1") == true)
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: doc))
        let after = DocumentTextController(document: reopened, scheme: .light)
        let hidden = try #require(after.storage.attribute(.attachment, at: 0, effectiveRange: nil) as? ImageAttachment)
        #expect(hidden.accessibilityLabel == nil)
        #expect(hidden.accessibilityElementsHidden)
        guard case .image(let picture) = hidden.inline.content else { Issue.record("Missing picture"); return }
        #expect(picture.rotation == 30 && picture.altText == "River & bridge")
    }

    @Test("Wrap distances come from the anchor, else the wrapping, else Word's own")
    func readsWrapDistances() throws {
        var image = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true)
        DrawingReader.readPlacement(
            of: try anchor(#" distT="25400" distB="50800" distL="228600" distR="0""#, wrap: "<wp:wrapSquare wrapText=\"bothSides\"/>"),
            into: &image
        )
        #expect(image.wrapDistances == WrapDistances(top: 2, bottom: 4, left: 18, right: 0))

        DrawingReader.readPlacement(
            of: try anchor("", wrap: #"<wp:wrapTight wrapText="bothSides" distL="38100" distR="38100"/>"#), into: &image
        )
        #expect(image.wrapDistances == WrapDistances(top: 0, bottom: 0, left: 3, right: 3))

        DrawingReader.readPlacement(of: try anchor("", wrap: "<wp:wrapTopAndBottom/>"), into: &image)
        #expect(image.wrapDistances == WrapDistances(top: 0, bottom: 0, left: 9, right: 9))
    }

    @Test("Wrap distances are written back as they were read")
    func writesWrapDistances() throws {
        let distances = WrapDistances(top: 2, bottom: 4, left: 18, right: 0)
        let image = InlineImage(
            relationshipID: "rId1", width: 100, height: 50, isFloating: true, wrap: .tight, wrapDistances: distances
        )
        let xml = DrawingWriter.xml(for: image, id: 1)
        #expect(xml.contains(#"distT="25400" distB="50800" distL="228600" distR="0""#))

        let drawing = try XMLLite.parse(Data(xml.replacingOccurrences(
            of: "<w:drawing>", with: #"<w:drawing xmlns:w="w" xmlns:wp="wp" xmlns:a="a" xmlns:pic="pic" xmlns:r="r">"#
        ).utf8))
        var back = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true)
        DrawingReader.readPlacement(of: try #require(drawing.firstChild(named: "anchor")), into: &back)
        #expect(back.wrapDistances == distances)
        #expect(back.wrap == .tight)

        let plain = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true, wrap: .square)
        #expect(DrawingWriter.xml(for: plain, id: 1).contains(#"distT="0" distB="0" distL="114300" distR="114300""#))
    }

    @Test("Through wrapping is read and written as through, not tight")
    func readsAndWritesThroughWrapping() throws {
        var image = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true)
        DrawingReader.readPlacement(of: try anchor("", wrap: #"<wp:wrapThrough wrapText="bothSides"/>"#), into: &image)
        #expect(image.wrap == .through)
        DrawingReader.readPlacement(of: try anchor("", wrap: #"<wp:wrapTight wrapText="bothSides"/>"#), into: &image)
        #expect(image.wrap == .tight)

        image.wrap = .through
        let xml = DrawingWriter.xml(for: image, id: 1)
        #expect(xml.contains("<wp:wrapThrough "))
        #expect(!xml.contains("wrapTight"))
    }

    @Test("Text keeps to a floating picture's wrap distances")
    func keepsToWrapDistances() throws {
        for (wrap, left) in [(ImageWrap.square, 36.0), (.tight, 0), (.square, 9)] {
            let (controller, _) = makeController()
            controller.textView.selectedRange = NSRange(location: 0, length: 0)
            controller.insertImage(png(width: 200, height: 100))
            controller.textView.selectedRange = NSRange(location: 0, length: 1)
            controller.updateSelectedImage { picture in
                picture.wrap = wrap
                picture.alignment = .trailing
                picture.width = 100
                picture.height = 50
                picture.wrapDistances.left = left
            }
            let layout = controller.layoutManager
            let placed = try #require(layout.placedFloats.first)
            let firstLine = layout.lineFragmentRect(forGlyphAt: 1, effectiveRange: nil)
            #expect(firstLine.maxX <= placed.frame.minX - left + 0.5, "\(wrap) \(left)")
            #expect(firstLine.maxX >= placed.frame.minX - left - 0.5, "\(wrap) \(left)")
        }

        // Above and below: the text below starts the bottom distance under the picture.
        let (controller, _) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 200, height: 100))
        controller.textView.selectedRange = NSRange(location: 0, length: 1)
        controller.updateSelectedImage { picture in
            picture.wrap = .topAndBottom
            picture.width = 100
            picture.height = 50
            picture.wrapDistances.bottom = 24
        }
        let layout = controller.layoutManager
        let placed = try #require(layout.placedFloats.first)
        // The text itself, which its paragraph's first line sets below the room it makes for the picture.
        let below = (1..<layout.numberOfGlyphs).lazy
            .map { layout.lineFragmentUsedRect(forGlyphAt: $0, effectiveRange: nil) }
            .first { $0.minY >= placed.frame.minY }
        #expect(try #require(below).minY >= placed.frame.maxY + 24 - 0.5)
    }

    @Test("Text kept to the larger side of a picture leaves the narrower side bare")
    func wrapsLargestSide() throws {
        for side in [WrapSide.both, .largest] {
            let (controller, latest) = makeController()
            controller.textView.selectedRange = NSRange(location: 0, length: 0)
            controller.insertImage(png(width: 200, height: 100))
            controller.textView.selectedRange = NSRange(location: 0, length: 1)
            controller.updateSelectedImage { picture in
                picture.wrap = .square
                picture.wrapSide = side
                picture.horizontalOffset = 60
                picture.width = 100
                picture.height = 50
            }
            let layout = controller.layoutManager
            let placed = try #require(layout.placedFloats.first)
            let firstLine = layout.lineFragmentRect(forGlyphAt: 1, effectiveRange: nil)
            if side == .largest {
                #expect(firstLine.minX >= placed.frame.maxX)
                let xml = Fixtures.text(try Fixtures.written(try #require(latest())), "word/document.xml")
                #expect(xml.contains("<wp:wrapSquare wrapText=\"largest\"/>"))
            } else {
                #expect(firstLine.maxX <= placed.frame.minX)
            }
        }
    }

    @Test("Word's wrapText says which side text keeps to")
    func readsWrapSide() throws {
        var image = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true)
        DrawingReader.readPlacement(of: try anchor("", wrap: "<wp:wrapSquare wrapText=\"largest\"/>"), into: &image)
        #expect(image.wrapSide == .largest)
        DrawingReader.readPlacement(of: try anchor("", wrap: "<wp:wrapTight wrapText=\"left\"/>"), into: &image)
        #expect(image.wrapSide == .left)
        DrawingReader.readPlacement(of: try anchor("", wrap: "<wp:wrapSquare wrapText=\"bothSides\"/>"), into: &image)
        #expect(image.wrapSide == .both)
    }

    @Test("A shape draws its own outline and its text in the text's formatting, until the text is edited")
    func shapeOutlineAndText() throws {
        let outline = ShapeOutline(width: 10, height: 10, elements: [
            .move(ShapePoint(x: 5, y: 0)), .line(ShapePoint(x: 10, y: 10)), .line(ShapePoint(x: 0, y: 10)), .close,
        ])
        var bold = RunStyle()
        bold.isBold = true
        bold.fontSize = 40
        bold.colorHex = "FF0000"
        var shape = ShapeSpec(fillHex: "00FF00", lineHex: nil, lineWidth: 0, text: "Big\nsmall", isTextBox: true,
                              paragraphs: [ShapeParagraph(runs: [ShapeRun(text: "Big", style: bold)], alignment: .center),
                                           ShapeParagraph(runs: [ShapeRun(text: "small")])], outline: outline)
        let path = ObjectRenderer.path(outline, in: CGRect(x: 0, y: 0, width: 100, height: 50))
        #expect(path.contains(CGPoint(x: 50, y: 40)))
        #expect(!path.contains(CGPoint(x: 5, y: 5)))

        let text = ObjectRenderer.formattedText(try #require(shape.formattedParagraphs), color: .black, centred: false)
        #expect(text.string == "Big\nsmall")
        #expect((text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize == 20)
        #expect((text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment == .center)

        let xml = DrawingWriter.shapeGraphic(shape)
        #expect(xml.contains("<a:custGeom>"))
        #expect(xml.contains("<a:moveTo><a:pt x=\"63500\" y=\"0\"/></a:moveTo>"))
        #expect(xml.contains("<w:jc w:val=\"center\"/>"))
        #expect(xml.contains("<w:b/>"))
        #expect(xml.contains("<w:color w:val=\"FF0000\"/>"))

        shape.text = "Edited"
        #expect(shape.formattedParagraphs == nil)
    }

    @Test("Objects placed on the pages of a Pages document sit on their own pages, as large as placed")
    func pagesObjectsOnTheirPages() throws {
        let document = try PagesReader.document(from: PagesWriterTests.data("FloatingObjects.pages"))
        let controller = DocumentTextController(document: document, scheme: .light)
        let layout = controller.layoutManager
        let geometry = controller.geometry
        let placed = layout.placedFloats.sorted { ($0.page, $0.frame.minY) < ($1.page, $1.frame.minY) }
        #expect(placed.map(\.page) == [0, 0, 0, 1])
        // Where Pages put them on the page, measured from its corner.
        for (float, (x, y)) in zip(placed, [(380.0, 120.0), (72, 330), (360, 420), (300, 100)]) {
            let pageTop = geometry.textTop(float.page) - geometry.shape(float.page).margins.top
            #expect(abs(float.frame.minX + geometry.textLeft - x) < 0.5)
            #expect(abs(float.frame.minY - pageTop - y) < 0.5)
        }
        #expect(placed.first?.frame.size == CGSize(width: 140, height: 100))
    }

    private static let diamond = WrapPolygon(points: [
        .init(x: 0.5, y: 0), .init(x: 1, y: 0.5), .init(x: 0.5, y: 1), .init(x: 0, y: 0.5), .init(x: 0.5, y: 0),
    ])

    @Test("The wrap polygon is read in fractions of the picture and written back in Word's units")
    func readsAndWritesWrapPolygon() throws {
        var image = InlineImage(relationshipID: "rId1", width: 100, height: 50, isFloating: true)
        DrawingReader.readPlacement(of: try anchor("", wrap: """
            <wp:wrapTight wrapText="bothSides"><wp:wrapPolygon edited="1"><wp:start x="10800" y="0"/>\
            <wp:lineTo x="21600" y="10800"/><wp:lineTo x="10800" y="21600"/><wp:lineTo x="0" y="10800"/>\
            <wp:lineTo x="10800" y="0"/></wp:wrapPolygon></wp:wrapTight>
            """), into: &image)
        #expect(image.wrapPolygon == WrapPolygon(points: Self.diamond.points, isEdited: true))

        let xml = DrawingWriter.xml(for: image, id: 1)
        #expect(xml.contains(#"<wp:wrapPolygon edited="1"><wp:start x="10800" y="0"/><wp:lineTo x="21600" y="10800"/>"#))

        DrawingReader.readPlacement(of: try anchor("", wrap: "<wp:wrapSquare wrapText=\"bothSides\"/>"), into: &image)
        #expect(image.wrapPolygon == nil)
    }

    @Test("Tight wrapping keeps clear of the whole outline across each band, through wrapping fills its open parts")
    func wrapPolygonBands() {
        // A U, open at the top: two arms 0–0.25 and 0.75–1 across, joined below halfway.
        let cup = WrapPolygon(points: [
            .init(x: 0, y: 0), .init(x: 0, y: 1), .init(x: 1, y: 1), .init(x: 1, y: 0),
            .init(x: 0.75, y: 0), .init(x: 0.75, y: 0.5), .init(x: 0.25, y: 0.5), .init(x: 0.25, y: 0),
        ])
        let tight = cup.exclusions(x: 100, y: 0, width: 100, height: 100, left: 5, right: 3, through: false, step: 10)
        #expect(tight.allSatisfy { $0.minX == 95 && $0.maxX == 203 })
        #expect(tight.count == 1)
        #expect(tight.first?.minY == 0 && tight.first?.maxY == 100)

        let through = cup.exclusions(x: 100, y: 0, width: 100, height: 100, left: 5, right: 3, through: true, step: 10)
        let upper = through.filter { $0.maxY <= 50 }
        #expect(Set(upper.map(\.minX)) == [95, 170])
        #expect(Set(upper.map(\.maxX)) == [128, 203])
        #expect(through.filter { $0.minY >= 50 }.allSatisfy { $0.minX == 95 && $0.maxX == 203 })

        // Each band of a diamond is as wide as the diamond is at that band's widest; the two across its middle are one.
        let bands = Self.diamond.exclusions(x: 0, y: 0, width: 100, height: 100, left: 0, right: 0, through: false, step: 10)
        #expect(bands.count == 9)
        #expect(bands[0] == WrapPolygon.Band(minX: 40, minY: 0, maxX: 60, maxY: 10))
        #expect(bands[4] == WrapPolygon.Band(minX: 0, minY: 40, maxX: 100, maxY: 60))
        #expect(bands[8] == WrapPolygon.Band(minX: 40, minY: 90, maxX: 60, maxY: 100))
    }

    @Test("Text wrapped tight follows the picture's outline line by line")
    func followsWrapPolygon() throws {
        let (controller, _) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 200, height: 100))
        controller.textView.selectedRange = NSRange(location: 0, length: 1)
        controller.updateSelectedImage { picture in
            picture.wrap = .tight
            picture.alignment = .trailing
            picture.width = 120
            picture.height = 120
            picture.wrapDistances.left = 0
            picture.wrapPolygon = Self.diamond
        }
        let layout = controller.layoutManager
        let placed = try #require(layout.placedFloats.first)
        var lines: [CGRect] = []
        var glyph = 1
        while glyph < layout.numberOfGlyphs {
            var range = NSRange()
            lines.append(layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range))
            glyph = max(glyph + 1, NSMaxRange(range))
        }
        let beside = lines.filter { $0.minY >= placed.frame.minY - 0.5 && $0.maxY <= placed.frame.maxY + 0.5 }
        #expect(beside.count >= 4)
        // The first line runs into the corner the diamond leaves free; the one across its middle stops at its point.
        let first = try #require(beside.first)
        let middle = try #require(beside.first { $0.minY <= placed.frame.midY && $0.maxY >= placed.frame.midY })
        #expect(first.maxX > placed.frame.minX + 20)
        #expect(middle.maxX <= placed.frame.minX + 0.5)
        #expect(first.maxX > middle.maxX + 20)
    }

    @Test("Text wrapped tight leaves a sliver beside the outline too narrow for words empty")
    func leavesNarrowSliversEmpty() throws {
        let (controller, _) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 200, height: 100))
        controller.textView.selectedRange = NSRange(location: 0, length: 1)
        controller.updateSelectedImage { picture in
            picture.wrap = .tight
            picture.alignment = .trailing
            picture.width = 240
            picture.height = 120
            picture.wrapPolygon = WrapPolygon(points: [.init(x: 0.5, y: 0), .init(x: 1, y: 1), .init(x: 0, y: 1), .init(x: 0.5, y: 0)])
        }
        let layout = controller.layoutManager
        let placed = try #require(layout.placedFloats.first)
        var right: [CGRect] = []
        var glyph = 1
        while glyph < layout.numberOfGlyphs {
            var range = NSRange()
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            if line.minX > placed.frame.minX { right.append(line) }
            glyph = max(glyph + 1, NSMaxRange(range))
        }
        // Beside the apex there is room, lower down there is not.
        #expect(!right.isEmpty)
        #expect(right.allSatisfy { $0.width >= PageLayoutManager.narrowestWrap - 0.5 }, "\(right)")
    }
}

extension PictureTests {
    @Test func pictureEdges() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 160, height: 80))
        var parts = try Fixtures.written(try #require(latest()))
        let effects = """
            <a:ln w="38100"><a:solidFill><a:srgbClr val="00FF00"/></a:solidFill></a:ln>
            <a:effectLst><a:outerShdw blurRad="25400" dist="127000" dir="0"><a:srgbClr val="0000FF"/></a:outerShdw>
            <a:softEdge rad="25400"/></a:effectLst>
            """
        let xml = Fixtures.text(parts, "word/document.xml")
        parts["word/document.xml"] = Data(xml.replacingOccurrences(of: "</pic:spPr>", with: effects + "</pic:spPr>").utf8)
        let document = try DOCXReader.document(fromParts: parts)
        guard case .image(let picture)? = document.allParagraphs.first?.inlines.first?.content else {
            Issue.record("Expected a picture")
            return
        }
        #expect(picture.softEdge == 2)
        #expect(picture.pictureStyle?.lineWidth == 3)
        let image = try #require(ImageStore().image(for: picture, in: document.package))
        #expect(abs(image.size.width - picture.width - 12) < 0.5)
        let cg = try #require(image.cgImage)
        let width = cg.width
        var row = [UInt8](repeating: 0, count: 4 * width)
        try row.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: width, height: 1, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: -cg.height / 2, width: width, height: cg.height))
        }
        #expect(row[3] < 140)
        let line = 4 * Int(2 * image.scale)
        #expect(row[line + 1] > 200 && row[line] < 10)
        let shadow = 4 * Int((picture.width + 5) * image.scale)
        #expect(row[shadow + 2] > 200 && row[shadow] < 10)
    }

    @Test func pictureAdjustments() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 80, height: 40))
        let document = try #require(latest())
        guard case .image(var picture)? = document.allParagraphs.first?.inlines.first?.content else {
            Issue.record("Expected a picture")
            return
        }
        let blip = try XMLLite.parse(Data("""
            <blip><grayscl/><lum bright="10000" contrast="-50000"/><alphaModFix amt="50%"/></blip>
            """.utf8))
        let store = ImageStore()
        let original = try #require(store.image(for: picture, in: document.package))
        picture.colorMatrix = DrawingReader.pictureMatrix(blip)
        let image = try #require(store.image(for: picture, in: document.package))
        #expect(image !== original)
        let cg = try #require(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        #expect(abs(Int(pixel[3]) - 128) <= 1)
        #expect(pixel[0] == pixel[1] && pixel[1] == pixel[2])
        #expect((45...109).contains(pixel[0]))
    }

    @Test func vectorAndRasterFallback() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 80, height: 40))
        var parts = try Fixtures.written(try #require(latest()))
        let xml = Fixtures.text(parts, "word/document.xml")
        let blip = try #require(xml.firstMatch(of: /<a:blip [^>]*?\/>/))
        let extended = String(blip.0.dropLast(2)) + """
            ><a:extLst><a:ext uri="{96DAC541-7B7A-43D3-8B79-37D633B846F1}">
            <asvg:svgBlip xmlns:asvg="http://schemas.microsoft.com/office/drawing/2016/SVG/main" r:embed="Vector"/>
            </a:ext></a:extLst></a:blip>
            """
        parts["word/document.xml"] = Data(xml.replacingOccurrences(of: String(blip.0), with: extended).utf8)
        let path = "word/_rels/document.xml.rels"
        parts[path] = Data(Fixtures.text(parts, path).replacingOccurrences(of: "</Relationships>", with: """
            <Relationship Id="Vector" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/Vector.svg"/>
            </Relationships>
            """).utf8)
        for valid in [true, false] {
            parts["word/media/Vector.svg"] = Data((valid ? ##"<svg xmlns="http://www.w3.org/2000/svg" width="63" height="27" viewBox="0 0 63 27"><rect width="63" height="27" fill="#ec4321"/></svg>"## : "<svg").utf8)
            let document = try DOCXReader.document(fromParts: parts)
            guard case .image(let picture)? = document.allParagraphs.first?.inlines.first?.content else {
                Issue.record("Expected embedded picture")
                return
            }
            #expect(picture.svgRelationshipID == (valid ? "Vector" : nil))
            let image = try #require(ImageStore().image(for: picture, in: document.package))
            #expect(image.size == (valid ? CGSize(width: 63, height: 27) : CGSize(width: 80, height: 40)))
        }
    }

    @Test func drawingOrderAndOverlap() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 80, height: 40))
        var document = try #require(latest())
        var paragraph = try #require(document.allParagraphs.first)
        guard case .image(var image)? = paragraph.inlines.first?.content else {
            Issue.record("Expected a picture")
            return
        }
        image.isFloating = true
        image.wrap = .inFrontOfText
        image.stackingOrder = 90
        image.allowsOverlap = false
        image.layoutInCell = false
        paragraph.inlines[0].content = .image(image)
        image.stackingOrder = 10
        paragraph.inlines.insert(Inline(.image(image)), at: 1)
        document.body = [.paragraph(paragraph)]
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let rendered = DocumentTextController(document: reopened, scheme: .light)
        let floats = rendered.layoutManager.placedFloats
        try #require(floats.count == 2)
        #expect(floats.map(\.stackingOrder) == [10, 90])
        #expect(floats[0].frame.minY >= floats[1].frame.maxY)
        if case .image(let first)? = reopened.allParagraphs.first?.inlines.first?.content {
            #expect(!first.layoutInCell)
            #expect(!first.allowsOverlap)
        }
    }

    @Test func relativePictureSizes() throws {
        let (controller, latest) = makeController()
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertImage(png(width: 200, height: 100))
        controller.textView.selectedRange = NSRange(location: 0, length: 1)
        controller.updateSelectedImage { $0.wrap = .inFrontOfText }
        var parts = try Fixtures.written(try #require(latest()))
        let relative = """
            <wp14:sizeRelH relativeFrom="margin"><wp14:pctWidth>50000</wp14:pctWidth></wp14:sizeRelH>
            <wp14:sizeRelV relativeFrom="page"><wp14:pctHeight>12500</wp14:pctHeight></wp14:sizeRelV>
            """
        let xml = Fixtures.text(parts, "word/document.xml")
            .replacingOccurrences(of: "<wp:anchor ", with: #"<wp:anchor xmlns:wp14="http://schemas.microsoft.com/office/word/2010/wordprocessingDrawing" "#)
            .replacingOccurrences(of: "</wp:anchor>", with: relative + "</wp:anchor>")
        parts["word/document.xml"] = Data(xml.utf8)
        var document = try DOCXReader.document(fromParts: parts)
        document.pageSetup.width = 14400
        document.pageSetup.height = 15840
        document.pageSetup.marginLeft = 1440
        document.pageSetup.marginRight = 1440
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let rendered = DocumentTextController(document: reopened, scheme: .light)
        let frame = try #require(rendered.layoutManager.placedFloats.first?.frame)
        #expect(abs(frame.width - 288) < 0.01)
        #expect(abs(frame.height - 99) < 0.01)
        rendered.textView.selectedRange = NSRange(location: 0, length: 1)
        rendered.updateSelectedImage { $0.crop.left = 0.1 }
        rendered.flush()
        let cropped = Fixtures.text(try Fixtures.written(rendered.document), "word/document.xml")
        #expect(cropped.contains("<wp14:pctWidth>50000</wp14:pctWidth>"))
        rendered.updateSelectedImage { $0.width = 111 }
        rendered.flush()
        let resized = Fixtures.text(try Fixtures.written(rendered.document), "word/document.xml")
        #expect(!resized.contains("wp14:pctWidth"))
        #expect(resized.contains("<wp14:pctHeight>12500</wp14:pctHeight>"))
    }

    @Test("Picture annotations keep anchor attributes, effects and click targets")
    func preserveDrawing() throws {
        let body = """
            <w:p><w:r><w:drawing xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
            xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
            <wp:anchor relativeHeight="73" allowOverlap="0"><wp:extent cx="127000" cy="254000"/>
            <wp:docPr name="Graph" id="7" descr="Before"><a:hlinkClick r:id="click"/></wp:docPr>
            <a:graphic><a:graphicData><pic:pic><pic:blipFill><a:blip r:link="link"/></pic:blipFill>
            <pic:spPr><a:effectLst><a:outerShdw blurRad="12700"/></a:effectLst></pic:spPr>
            </pic:pic></a:graphicData></a:graphic></wp:anchor></w:drawing></w:r></w:p>
            """
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        for (key, value) in [("alt", "After"), ("decorative", "1"), ("rotation", "45")] {
            let id = try #require(doc.pictureFields.first { $0.id.hasSuffix("/" + key) }?.id)
            let changed = doc.editInspectorField(id, value: value)
            try #require(changed)
        }
        let xml = Fixtures.text(try Fixtures.written(doc), "word/document.xml")
        for attribute in ["relativeHeight=\"73\"", "allowOverlap=\"0\"", "r:id=\"click\"", "blurRad=\"12700\"",
                          "descr=\"After\"", "rot=\"2700000\"", "adec:decorative"] {
            #expect(xml.contains(attribute))
        }
    }

    @Test("Resizing a linked picture keeps its description and click link")
    func linkedPicture() throws {
        let body = """
            <w:p><w:r><w:drawing><wp:inline xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><wp:extent cx="127000" cy="254000"/>
            <wp:docPr name="Graph" id="7" descr="A &amp; B"><a:hlinkClick r:id="click"/></wp:docPr>
            <a:graphic><a:graphicData><a:blip r:link="link"/></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        guard case .image(var image) = document.allParagraphs.first?.inlines.first?.content else {
            Issue.record("Missing picture")
            return
        }
        #expect(image.relationshipID == "link")
        #expect(image.altText == "A & B")
        image.width = 25
        let xml = DrawingWriter.xml(for: image, id: 1)
        #expect(xml.contains("descr=\"A &amp; B\""))
        #expect(xml.contains("r:id=\"click\""))
        #expect(xml.contains("r:link=\"link\""))
    }
}

extension PictureTests {
    @Test("Editing a picture link leaves other users of the same relationship alone")
    func pictureLinks() throws {
        let body = """
            <w:p><w:r><w:drawing><wp:inline xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><wp:extent cx="127000" cy="254000"/>
            <wp:docPr name="Graph" id="7"><a:hlinkClick r:id="rIdLink" tooltip="Report"/></wp:docPr>
            <a:graphic><a:graphicData><a:blip r:link="link"/></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
            """
        var doc = try DOCXReader.document(fromParts: Fixtures.parts(body: body + body))
        func links(_ document: WordDocument) -> [WordFormField] {
            document.pictureFields.filter { $0.id.hasSuffix("/link") }
        }
        let original = "https://example.com/"
        let replacement = "https://example.org/?q=1&lang=en"
        #expect(links(doc).map(\.value) == [original, original])
        let id = try #require(links(doc).first?.id)
        let rejected = doc.editInspectorField(id, value: "javascript:alert(1)")
        #expect(!rejected)
        #expect(doc.package.addedLinks.isEmpty)
        let firstEdit = doc.editInspectorField(id, value: "https://example.org/draft")
        try #require(firstEdit)
        let edited = doc.editInspectorField(id, value: replacement)
        try #require(edited)
        #expect(Array(doc.package.addedLinks.values) == [replacement])
        let parts = try Fixtures.written(doc)
        #expect(Fixtures.text(parts, "word/document.xml").contains("tooltip=\"Report\""))
        doc = try DOCXReader.document(fromParts: parts)
        #expect(links(doc).map(\.value) == [replacement, original])
        let newID = try #require(links(doc).first?.id)
        let cleared = doc.editInspectorField(newID, value: "")
        try #require(cleared)
        doc = try DOCXReader.document(fromParts: Fixtures.written(doc))
        #expect(links(doc).map(\.value) == ["", original])
    }
}
