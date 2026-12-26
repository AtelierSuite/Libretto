import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@MainActor
@Suite("Shapes, charts and diagrams")
struct DrawingTests {
    private static let wps = "http://schemas.microsoft.com/office/word/2010/wordprocessingShape"

    /// The fixture package with a body of its own, extra parts, and relationships to them.
    private func parts(body: String, extra: [String: String], relationships: String) -> [String: Data] {
        var parts = Fixtures.parts(body: body)
        for (path, xml) in extra { parts[path] = Data(xml.utf8) }
        var rels = String(decoding: parts["word/_rels/document.xml.rels"]!, as: UTF8.self)
        rels = rels.replacingOccurrences(of: "</Relationships>", with: relationships + "</Relationships>")
        parts["word/_rels/document.xml.rels"] = Data(rels.utf8)
        // The drawing prefixes the body uses.
        var document = String(decoding: parts["word/document.xml"]!, as: UTF8.self)
        let declarations = [
            "xmlns:wp=\"\(OOXML.drawingNamespace)\"", "xmlns:a=\"\(OOXML.drawingMainNamespace)\"",
            "xmlns:wps=\"\(Self.wps)\"", "xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"",
            "xmlns:dgm=\"http://schemas.openxmlformats.org/drawingml/2006/diagram\"",
            "xmlns:mc2=\"http://schemas.openxmlformats.org/markup-compatibility/2006\"",
        ].joined(separator: " ")
        document = document.replacingOccurrences(of: "<w:document ", with: "<w:document \(declarations) ")
        parts["word/document.xml"] = Data(document.utf8)
        return parts
    }

    private func drawing(_ graphic: String) -> String {
        """
        <w:p><w:r><w:drawing><wp:inline><wp:extent cx="1905000" cy="1270000"/><wp:docPr id="7" name="Thing"/>\
        \(graphic)</wp:inline></w:drawing></w:r></w:p>
        """
    }

    private func object(_ document: WordDocument) -> (InlineImage, DrawingObject)? {
        for inline in document.allParagraphs.flatMap(\.inlines) {
            if case .image(let image) = inline.content, let object = image.object { return (image, object) }
        }
        return nil
    }

    @Test("A text box goes in floating, its text is written into it, and it reads back")
    func textBox() throws {
        var document = WordDocument()
        document.body = [.paragraph(Paragraph(text: "Around the box"))]
        let controller = DocumentTextController(document: document, scheme: .light)
        var latest: WordDocument?
        controller.onChange = { latest = $0 }
        controller.textView.selectedRange = NSRange(location: 0, length: 0)
        controller.insertShape("rect", isTextBox: true)
        controller.updateSelectedShape { $0.text = "Note\nwell" }

        let written = try Fixtures.written(try #require(latest))
        let xml = Fixtures.text(written, "word/document.xml")
        #expect(xml.contains("<wps:cNvSpPr txBox=\"1\"/>"))
        #expect(xml.contains("<w:txbxContent><w:p><w:r><w:t xml:space=\"preserve\">Note</w:t></w:r></w:p><w:p><w:r><w:t xml:space=\"preserve\">well</w:t></w:r></w:p></w:txbxContent>"))
        #expect(xml.contains("xmlns:wps=\"\(Self.wps)\""))
        let (image, object) = try #require(object(try DOCXReader.document(fromParts: written)))
        guard case .shape(var read) = object else { Issue.record("not a shape"); return }
        // Its text in its paragraphs' formatting, set from the top, in from the edges as Word sets it.
        #expect(read.formattedParagraphs?.map(\.text) == ["Note", "well"])
        #expect(read.textAnchor == .top)
        #expect(read.textInsets == .word)
        read.originalFillHex = nil
        read.originalLineHex = nil
        read.paragraphs = nil
        read.textAnchor = nil
        read.textInsets = nil
        #expect(read == ShapeSpec(geometry: "rect", fillHex: "FFFFFF", lineHex: "000000", lineWidth: 0.75,
                                  text: "Note\nwell", isTextBox: true, originalText: "Note\nwell"))
        #expect(image.wrap == .square)
        #expect(controller.layoutManager.placedFloats.count == 1)
    }

    @Test("A shape Word wrote with a fallback is drawn, kept whole, and its text can change")
    func shapeWithFallback() throws {
        let body = """
            <w:p><w:r><mc2:AlternateContent><mc2:Choice Requires="wps"><w:drawing><wp:anchor behindDoc="0">\
            <wp:positionH relativeFrom="margin"><wp:align>center</wp:align></wp:positionH>\
            <wp:positionV relativeFrom="paragraph"><wp:posOffset>0</wp:posOffset></wp:positionV>\
            <wp:extent cx="1270000" cy="635000"/><wp:wrapTopAndBottom/><wp:docPr id="3" name="Oval 3"/>\
            <a:graphic><a:graphicData uri="\(Self.wps)"><wps:wsp><wps:spPr><a:prstGeom prst="ellipse"/>\
            <a:solidFill><a:schemeClr val="accent2"/></a:solidFill></wps:spPr><wps:txbx><w:txbxContent><w:p><w:r>\
            <w:t>Hi</w:t></w:r></w:p></w:txbxContent></wps:txbx><wps:bodyPr/></wps:wsp></a:graphicData></a:graphic>\
            </wp:anchor></w:drawing></mc2:Choice><mc2:Fallback><w:pict/></mc2:Fallback></mc2:AlternateContent></w:r></w:p>
            """
        let document = try DOCXReader.document(fromParts: parts(body: body, extra: [:], relationships: ""))
        let (image, object) = try #require(object(document))
        guard case .shape(let shape) = object else { Issue.record("not a shape"); return }
        #expect(shape.geometry == "ellipse")
        #expect(shape.fillHex == "ED7D31")
        #expect(shape.text == "Hi")
        #expect(image.wrap == .topAndBottom)
        #expect(image.alignment == .center)
        #expect(!document.unsupportedFeatures.features.contains(.shapes))
        #expect(Fixtures.text(try Fixtures.written(document), "word/document.xml").contains("<mc2:Fallback><w:pict/></mc2:Fallback>"))

        var edited = document
        guard case .paragraph(var paragraph) = edited.body[0], case .image(var picture) = paragraph.inlines[0].content else {
            Issue.record("not the block expected")
            return
        }
        var changed = shape
        changed.text = "Hello"
        picture.object = .shape(changed)
        picture.isEdited = true
        paragraph.inlines[0].content = .image(picture)
        edited.body[0] = .paragraph(paragraph)
        let xml = Fixtures.text(try Fixtures.written(edited), "word/document.xml")
        #expect(xml.contains("<w:t xml:space=\"preserve\">Hello</w:t>"))
        #expect(xml.contains("<a:schemeClr val=\"accent2\"/>"))
    }

    @Test("A line thinner than its stroke, such as a rule, is drawn along its middle")
    func hairline() {
        // Word writes a horizontal rule as a connector 0.05pt tall with a 0.75pt line; its picture is 1pt tall.
        let shape = ShapeSpec(geometry: "straightConnector1", fillHex: nil, lineHex: "000000", lineWidth: 0.75)
        let outline = ObjectRenderer.outlineRect(for: shape, in: CGRect(x: 0, y: 0, width: 336, height: 1))
        #expect(!outline.isNull)
        #expect(outline == CGRect(x: 0.875, y: 0.5, width: 334.25, height: 0))
        let path = ObjectRenderer.path(shape.geometry, in: outline)
        #expect(path.bounds.minX.isFinite && path.bounds.width > 300)
        let image = ObjectRenderer.image(for: .shape(shape), size: CGSize(width: 336, height: 0.05))
        #expect(image.size == CGSize(width: 336, height: 1))
    }

    @Test("A chart is read from its part's cached values and drawn")
    func chart() throws {
        let chartXML = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" \
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><c:chart><c:title><c:tx><c:rich><a:p><a:r>\
            <a:t>Sales</a:t></a:r></a:p></c:rich></c:tx></c:title><c:plotArea><c:barChart><c:barDir val="col"/>\
            <c:grouping val="clustered"/><c:ser><c:tx><c:strRef><c:strCache><c:pt idx="0"><c:v>2025</c:v></c:pt></c:strCache>\
            </c:strRef></c:tx><c:cat><c:strRef><c:strCache><c:ptCount val="3"/><c:pt idx="0"><c:v>North</c:v></c:pt>\
            <c:pt idx="1"><c:v>South</c:v></c:pt><c:pt idx="2"><c:v>West</c:v></c:pt></c:strCache></c:strRef></c:cat>\
            <c:val><c:numRef><c:numCache><c:ptCount val="3"/><c:pt idx="0"><c:v>4</c:v></c:pt><c:pt idx="1"><c:v>7.5</c:v></c:pt>\
            <c:pt idx="2"><c:v>2</c:v></c:pt></c:numCache></c:numRef></c:val></c:ser></c:barChart></c:plotArea></c:chart></c:chartSpace>
            """
        let body = drawing("""
            <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">\
            <c:chart r:id="rIdChart"/></a:graphicData></a:graphic>
            """)
        let document = try DOCXReader.document(fromParts: parts(
            body: body, extra: ["word/charts/chart1.xml": chartXML],
            relationships: "<Relationship Id=\"rIdChart\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart\" Target=\"charts/chart1.xml\"/>"
        ))
        let (image, object) = try #require(object(document))
        var series = ChartSpec.Series(name: "2025", values: [4, 7.5, 2])
        series.barWidth = 0.7
        var expected = ChartSpec(kind: .column, title: "Sales", categories: ["North", "South", "West"],
                                 series: [series], legend: nil)
        expected.headingLines = [.init(runs: [.init(value: "Sales", font: .init(size: 11, color: "000000", bold: true))])]
        #expect(object == .chart(expected))
        let drawn = try #require(ImageStore().image(for: image, in: document.package))
        #expect(drawn.size == CGSize(width: 150, height: 100))
    }

    @Test func scatterAnnotations() throws {
        let xml = """
        <plotArea><scatterChart><ser>
        <trendline><trendlineType val="linear"/></trendline>
        <errBars><errDir val="y"/><errValType val="fixedVal"/><val val="1"/></errBars>
        <xVal><numLit><pt idx="0"><v>0</v></pt><pt idx="1"><v>2</v></pt></numLit></xVal>
        <yVal><numLit><pt idx="0"><v>0</v></pt><pt idx="1"><v>4</v></pt></numLit></yVal>
        </ser></scatterChart></plotArea>
        """
        let root = try XMLLite.parse(Data("<chart>\(xml)</chart>".utf8))
        let series = try #require(DrawingObjectReader.chart(root)?.series.first)
        #expect(series.segments == [[0, 0, 0, 0.25], [1, 0.75, 1, 1], [0, 0, 1, 1]])
    }

    @Test func richDiagramLabel() throws {
        let xml = """
            <spTree><grpSpPr><xfrm><ext cx="2540000" cy="2540000"/></xfrm></grpSpPr>
            <sp><spPr><xfrm><off x="0" y="0"/><ext cx="2540000" cy="1270000"/></xfrm></spPr>
            <txBody><lstStyle><lvl2pPr algn="r"><defRPr sz="1400" b="1"/></lvl2pPr></lstStyle>
            <p><pPr lvl="1"><spcBef><spcPts val="250"/></spcBef></pPr>
            <r><t>Step </t></r><r><rPr b="0" i="1"/><t>1</t></r><br/><fld><t>Plan</t></fld></p>
            </txBody></sp></spTree>
            """
        let group = try #require(DrawingObjectReader.group(XMLLite.parse(Data(xml.utf8))))
        let paragraphs = try #require(group.shapes.first?.formattedParagraphs)
        let label = try #require(paragraphs.first)
        #expect(label.text == "Step 1\nPlan")
        #expect(label.alignment == .trailing && label.spaceBefore == 2.5)
        #expect(label.runs.map(\.style.isBold) == [true, false, true, true])
        #expect(label.runs[1].style.isItalic == true)
        let text = ObjectRenderer.formattedText(paragraphs, color: .black, centred: true, scale: 1.5)
        let font = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        #expect(font.pointSize == 21)
    }

    @Test func nestedDiagramTransform() throws {
        let xml = """
            <spTree><grpSpPr><xfrm><off x="900" y="200"/><ext cx="2540000" cy="2540000"/>
            <chOff x="100" y="100"/><chExt cx="400" cy="400"/></xfrm></grpSpPr>
            <grpSp><grpSpPr><xfrm rot="5400000" flipH="1"><off x="200" y="200"/><ext cx="200" cy="200"/>
            <chOff x="10" y="20"/><chExt cx="100" cy="100"/></xfrm></grpSpPr>
            <sp><spPr><xfrm rot="600000"><off x="10" y="60"/><ext cx="20" cy="20"/></xfrm></spPr>
            <txBody><bodyPr anchor="ctr"/><p><pPr><defRPr sz="1400"/></pPr><r><rPr lang="en-US"/>
            <t>Start</t></r></p></txBody></sp></grpSp></spTree>
            """
        let group = try #require(DrawingObjectReader.group(XMLLite.parse(Data(xml.utf8))))
        let node = try #require(group.shapes.first)
        let frame = try #require(node.frame)
        #expect(group.width == 200 && group.height == 200)
        #expect(abs(frame.x - 90) < 0.001 && abs(frame.y - 130) < 0.001)
        #expect(frame.width == 20 && frame.height == 20)
        #expect(node.rotation == 80 && node.flipsHorizontally)
        #expect(node.text == "Start" && node.fontSize == 14)
    }

    @Test func routedConnectors() throws {
        for kind in ["bentConnector", "curvedConnector"] {
            for count in 2...5 {
                let xml = """
                    <spPr><prstGeom prst="\(kind)\(count)"><avLst><gd name="adj1" fmla="val -25000"/>
                    <gd name="adj2" fmla="val 60000"/><gd name="adj3" fmla="val 75000"/></avLst></prstGeom>
                    <ln><tailEnd type="triangle"/></ln></spPr>
                    """
                var shape = ShapeSpec()
                DrawingObjectReader.read(properties: try XMLLite.parse(Data(xml.utf8)), style: nil, into: &shape)
                let route = try #require(shape.connectorDirections)
                #expect(route.first == ShapePoint(x: count == 2 ? 1 : -1, y: 0))
                let vertical = count == 2 || count == 4
                #expect(route.last == ShapePoint(x: vertical ? 0 : 1, y: vertical ? 1 : 0))
                #expect(shape.fillHex == nil && shape.lineEnd != nil)
                #expect(shape.outline?.elements.count == (kind == "bentConnector" ? count + 1 : count))
            }
        }
    }

    @Test func diagramRelationships() throws {
        let data = """
        <dataModel><ptLst>
        <pt modelId="b"><t><p><r><t>Second</t></r></p></t></pt>
        <pt modelId="a"><t><p><r><t>First</t></r></p></t></pt>
        <pt modelId="c"><t><p><r><t>Third</t></r></p></t></pt>
        <pt modelId="root" type="doc"/></ptLst>
        <cxnLst><cxn srcId="root" destId="a"/><cxn srcId="a" destId="c" srcOrd="1"/>
        <cxn srcId="a" destId="b" srcOrd="0"/></cxnLst></dataModel>
        """
        let model = try XMLLite.parse(Data(data.utf8))
        func layout(_ type: String) throws -> [ShapeSpec] {
            let xml = "<layoutDef><layoutNode><alg type=\"\(type)\"/></layoutNode></layoutDef>"
            return DiagramLayout.shapes(data: model, layout: try XMLLite.parse(Data(xml.utf8)), colors: nil)
        }
        let hierarchy = try layout("hierRoot")
        #expect(hierarchy.filter { $0.geometry == "line" }.count == 4)
        #expect(hierarchy.suffix(3).map(\.text) == ["First", "Second", "Third"])
        let process = try layout("lin")
        #expect(process.filter { $0.lineEnd != nil }.count == 2)
        #expect(process.suffix(3).compactMap { $0.frame?.x } == [0, 148, 296])
        let cycle = try layout("cycle")
        #expect(cycle.filter { $0.lineEnd != nil }.count == 3)
        let broken = data.replacingOccurrences(of: "srcId=\"root\"", with: "srcId=\"c\"")
        let cyclic = try XMLLite.parse(Data(broken.utf8))
        let nodes = DiagramLayout.shapes(data: cyclic, layout: nil, colors: nil)
        #expect(nodes.filter { !$0.text.isEmpty }.count == 3)
    }

    @Test func diagramWithoutCachedDrawing() throws {
        let data = """
        <dataModel><ptLst><pt><t><p><r><t>One</t></r></p></t></pt>
        <pt type="pres"><t><p><r><t>Duplicate</t></r></p></t></pt>
        <pt type="node"><t><p><r><t>Two</t></r></p></t></pt></ptLst></dataModel>
        """
        let body = drawing("""
        <a:graphic><a:graphicData uri="\(DrawingObjectReader.diagramURI)"><dgm:relIds r:dm="data"/></a:graphicData></a:graphic>
        """)
        let document = try DOCXReader.document(fromParts: parts(
            body: body, extra: ["word/diagrams/data1.xml": data],
            relationships: #"<Relationship Id="data" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramData" Target="diagrams/data1.xml"/>"#
        ))
        guard case .diagram(let nodes)? = object(document)?.1 else { Issue.record("Missing diagram"); return }
        #expect(nodes.map(\.text) == ["One", "Two"])
        #expect(document.unsupportedFeatures.features.contains(.simplifiedObjects))
    }

    @Test("A SmartArt diagram is drawn from the shapes Word last laid it out as")
    func diagram() throws {
        let data = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <dgm:dataModel xmlns:dgm="http://schemas.openxmlformats.org/drawingml/2006/diagram" \
            xmlns:dsp="http://schemas.microsoft.com/office/drawing/2008/diagram" \
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><dgm:ptLst/><dgm:extLst><a:ext>\
            <dsp:dataModelExt relId="rIdDrawing"/></a:ext></dgm:extLst></dgm:dataModel>
            """
        let shapes = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <dsp:drawing xmlns:dsp="http://schemas.microsoft.com/office/drawing/2008/diagram" \
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><dsp:spTree>\
            <dsp:sp><dsp:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="635000" cy="635000"/></a:xfrm><a:prstGeom prst="roundRect"/>\
            <a:solidFill><a:srgbClr val="4472C4"/></a:solidFill></dsp:spPr><dsp:txBody><a:p><a:r><a:rPr sz="1800"/><a:t>Plan</a:t></a:r></a:p></dsp:txBody></dsp:sp>\
            <dsp:sp><dsp:spPr><a:xfrm><a:off x="1270000" y="0"/><a:ext cx="635000" cy="635000"/></a:xfrm><a:prstGeom prst="roundRect"/></dsp:spPr>\
            <dsp:txBody><a:p><a:r><a:t>Do</a:t></a:r></a:p></dsp:txBody></dsp:sp></dsp:spTree></dsp:drawing>
            """
        let body = drawing("""
            <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/diagram">\
            <dgm:relIds r:dm="rIdData" r:lo="rIdLayout" r:qs="rIdStyle" r:cs="rIdColors"/></a:graphicData></a:graphic>
            """)
        let document = try DOCXReader.document(fromParts: parts(
            body: body, extra: ["word/diagrams/data1.xml": data, "word/diagrams/drawing1.xml": shapes],
            relationships: """
                <Relationship Id="rIdData" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramData" Target="diagrams/data1.xml"/>\
                <Relationship Id="rIdDrawing" Type="\(DrawingObjectReader.diagramDrawingType)" Target="diagrams/drawing1.xml"/>
                """
        ))
        guard case .diagram(let parts)? = object(document)?.1 else { Issue.record("no diagram"); return }
        #expect(parts.map(\.text) == ["Plan", "Do"])
        #expect(parts[1].frame == ShapeFrame(x: 100, y: 0, width: 50, height: 50))
        #expect(parts[0].fontSize == 18)

        let local = try DOCXReader.document(fromParts: self.parts(
            body: body, extra: ["word/diagrams/data1.xml": data, "word/diagrams/drawing1.xml": shapes,
                                "word/diagrams/_rels/data1.xml.rels": """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                <Relationship Id="rIdDrawing" Type="\(DrawingObjectReader.diagramDrawingType)" Target="drawing1.xml"/>
                </Relationships>
                """],
            relationships: #"<Relationship Id="rIdData" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramData" Target="diagrams/data1.xml"/>"#
        ))
        let reopened = try DOCXReader.document(from: DOCXWriter.data(from: local))
        let (image, restored) = try #require(object(reopened))
        #expect(restored == .diagram(parts))
        #expect(ImageStore().image(for: image, in: reopened.package) != nil)
    }
}
