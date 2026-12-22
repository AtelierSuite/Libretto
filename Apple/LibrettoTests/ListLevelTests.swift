import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("List levels")
struct ListLevelTests {
    private static let numbering = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:numbering xmlns:w="\(Fixtures.w)">\
        <w:abstractNum w:abstractNumId="0">\
        <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="upperRoman"/><w:lvlText w:val="Article %1"/>\
        <w:lvlJc w:val="right"/><w:pPr><w:ind w:left="720" w:hanging="180"/></w:pPr>\
        <w:rPr><w:b/><w:color w:val="FF0000"/></w:rPr></w:lvl>\
        <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:isLgl/><w:suff w:val="space"/>\
        <w:lvlText w:val="%1.%2"/><w:pPr><w:ind w:left="0" w:firstLine="0"/></w:pPr></w:lvl>\
        <w:lvl w:ilvl="2"><w:start w:val="1"/><w:numFmt w:val="lowerLetter"/><w:lvlRestart w:val="0"/>\
        <w:suff w:val="nothing"/><w:lvlText w:val="(%3)"/></w:lvl>\
        </w:abstractNum>\
        <w:abstractNum w:abstractNumId="1"><w:styleLink w:val="Outline"/>\
        <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1)"/></w:lvl></w:abstractNum>\
        <w:abstractNum w:abstractNumId="2"><w:numStyleLink w:val="Outline"/></w:abstractNum>\
        <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>\
        <w:num w:numId="2"><w:abstractNumId w:val="2"/></w:num>\
        <w:num w:numId="3"><w:abstractNumId w:val="0"/><w:lvlOverride w:ilvl="0">\
        <w:lvl w:ilvl="0"><w:start w:val="5"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1:"/></w:lvl>\
        </w:lvlOverride></w:num>\
        </w:numbering>
        """

    private static func item(_ text: String, list: Int, level: Int) -> String {
        """
        <w:p><w:pPr><w:numPr><w:ilvl w:val="\(level)"/><w:numId w:val="\(list)"/></w:numPr></w:pPr>\
        <w:r><w:t>\(text)</w:t></w:r></w:p>
        """
    }

    private func document(_ items: [(Int, Int)]) throws -> WordDocument {
        var parts = Fixtures.parts(body: items.enumerated().map { Self.item("Item \($0.offset)", list: $0.element.0, level: $0.element.1) }.joined())
        parts["word/numbering.xml"] = Data(Self.numbering.utf8)
        return try DOCXReader.document(fromParts: parts)
    }

    private func labels(_ document: WordDocument) -> [String] {
        var counter = ListCounter(styles: document.styles, numbering: document.numbering)
        return document.allParagraphs.compactMap { counter.label(for: $0.properties) }
    }

    @Test("A level's alignment, suffix, restart, legal numbering and marker formatting are read")
    func reads() throws {
        let numbering = try document([(1, 0)]).numbering
        let first = try #require(numbering.level(0, of: 1))
        #expect(first.alignment == .right)
        #expect(first.suffix == .tab)
        #expect(first.markerStyle?.isBold == true)
        #expect(first.markerStyle?.colorHex == "FF0000")
        let second = try #require(numbering.level(1, of: 1))
        #expect(second.isLegal)
        #expect(second.suffix == .space)
        #expect(second.firstLine == 0)
        let third = try #require(numbering.level(2, of: 1))
        #expect(third.restartLevel == 0)
        #expect(third.suffix == .nothing)
    }

    @Test("Legal numbering shows every level in arabic numerals")
    func legal() throws {
        #expect(labels(try document([(1, 0), (1, 0), (1, 1), (1, 1)])) == ["Article I", "Article II", "2.1", "2.2"])
    }

    @Test("A level that never restarts counts on under the next item above it")
    func restart() throws {
        #expect(labels(try document([(1, 0), (1, 2), (1, 2), (1, 0), (1, 2), (1, 1), (1, 1)]))
            == ["Article I", "(a)", "(b)", "Article II", "(c)", "2.1", "2.2"])
    }

    @Test("A list that names a list style uses that style's levels, and an instance its own")
    func linkedAndOverridden() throws {
        #expect(labels(try document([(2, 0), (2, 0)])) == ["1)", "2)"])
        #expect(labels(try document([(3, 0), (3, 0)])) == ["5:", "6:"])
    }

    @Test("A marker carries its alignment and formatting, and its suffix says where the text starts")
    func placement() throws {
        let document = try document([(1, 0), (1, 1), (1, 2)])
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        var labeler = ListLabeler(context: context)
        let boxes = document.allParagraphs.prefix(3).compactMap { labeler.label(for: $0.properties) }
        #expect(boxes.count == 3)
        #expect(boxes[0].alignment == .right)
        #expect(boxes[0].indent == 27)
        #expect(boxes[0].style?.colorHex == "FF0000")
        // Hung in the indent, the text starts at the indent.
        #expect(boxes[0].textStart == nil)

        let font = Typography.font(for: document.styles.resolvedRunStyle(RunStyle(), paragraphStyleID: nil), styles: document.styles)
        let width = ("1.1" as NSString).size(withAttributes: [.font: font]).width
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        #expect(abs((boxes[1].textStart ?? 0) - (width + space)) < 0.01)
        let bare = ("(a)" as NSString).size(withAttributes: [.font: font]).width
        #expect(abs((boxes[2].textStart ?? 0) - bare) < 0.01)

        let rendered = DocumentRenderer.render(document.body, context: context).string
        let second = (rendered.string as NSString).range(of: "Item 1")
        let style = rendered.attribute(.paragraphStyle, at: second.location, effectiveRange: nil) as? NSParagraphStyle
        #expect(abs((style?.firstLineHeadIndent ?? 0) - (width + space)) < 0.01)
    }

    @Test func pictureBullets() throws {
        var parts = Fixtures.parts(body: Self.item("First", list: 1, level: 0) + Self.item("Second", list: 2, level: 0))
        let xml = """
        <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:v="urn:schemas-microsoft-com:vml" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <w:numPicBullet w:numPicBulletId="4"><w:pict><v:shape style="width:16px;height:9pt"><v:imagedata r:id="rId1"/></v:shape></w:pict></w:numPicBullet><w:numPicBullet w:numPicBulletId="5"><w:pict><v:shape style="width:16px;height:9pt"><v:imagedata r:id="rId2"/></v:shape></w:pict></w:numPicBullet>
        <w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:lvlPicBulletId w:val="4"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum>
        <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
        <w:num w:numId="2"><w:abstractNumId w:val="0"/><w:lvlOverride w:ilvl="0"><w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:lvlPicBulletId w:val="5"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:lvlOverride></w:num>
        </w:numbering>
        """
        parts["word/numbering.xml"] = Data(xml.utf8)
        parts["word/_rels/numbering.xml.rels"] = Data(#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/marker.png"/></Relationships>"#.utf8)
        parts["word/media/marker.png"] = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC")
        let document = try DOCXReader.document(fromParts: parts)
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        var labeler = ListLabeler(context: RenderContext(document: saved, scheme: .light, images: ImageStore()))
        let labels = saved.allParagraphs.compactMap { labeler.label(for: $0.properties) }
        try #require(labels.count == 2)
        #expect(labels[0].picture?.width == 1)
        #expect(labels[0].pictureSize == CGSize(width: 12, height: 9))
        #expect(labels[1].picture == nil && labels[1].text == "•")
    }

    @Test("A marker wider than its hanging indent pushes the text to the next tab stop")
    func wideMarker() throws {
        let document = try document([(3, 0)])
        var context = RenderContext(document: document, scheme: .light, images: ImageStore())
        context.defaultTabInterval = 36
        var labeler = ListLabeler(context: context)
        var properties = try #require(document.allParagraphs.first).properties
        properties.indentLeft = 1440
        properties.indentFirstLine = -40
        #expect(labeler.label(for: properties)?.textStart == 108)
    }
}
