import Foundation
import Testing
import UIKit
@testable import LibrettoEngine

/// Charts read from their parts' cached values and drawn: the kinds, combined
/// kinds, legends and colours Libretto draws as Word does.
@Suite("Chart kinds and styling")
struct ChartDrawingTests {
    private static let chartURI = "http://schemas.openxmlformats.org/drawingml/2006/chart"
    private static let chartType = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart"

    private func document(body: String, extra: [String: Data], relationships: String) throws -> WordDocument {
        var parts = Fixtures.parts(body: body)
        for (path, data) in extra { parts[path] = data }
        var rels = String(decoding: parts["word/_rels/document.xml.rels"]!, as: UTF8.self)
        rels = rels.replacingOccurrences(of: "</Relationships>", with: relationships + "</Relationships>")
        parts["word/_rels/document.xml.rels"] = Data(rels.utf8)
        var xml = String(decoding: parts["word/document.xml"]!, as: UTF8.self)
        let declarations = [
            "xmlns:wp=\"\(OOXML.drawingNamespace)\"", "xmlns:a=\"\(OOXML.drawingMainNamespace)\"",
            "xmlns:c=\"\(Self.chartURI)\"",
        ].joined(separator: " ")
        xml = xml.replacingOccurrences(of: "<w:document ", with: "<w:document \(declarations) ")
        parts["word/document.xml"] = Data(xml.utf8)
        return try DOCXReader.document(fromParts: parts)
    }

    private func images(_ document: WordDocument) -> [InlineImage] {
        document.allParagraphs.flatMap(\.inlines).compactMap {
            if case .image(let image) = $0.content { return image } else { return nil }
        }
    }

    private func chartDocument(_ plot: String, legend: String = "") throws -> WordDocument {
        let chart = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <c:chartSpace xmlns:c="\(Self.chartURI)" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">\
            <c:chart><c:plotArea>\(plot)</c:plotArea>\(legend)</c:chart></c:chartSpace>
            """
        let body = """
            <w:p><w:r><w:drawing><wp:inline><wp:extent cx="3810000" cy="2540000"/><wp:docPr id="7" name="Chart 7"/>\
            <a:graphic><a:graphicData uri="\(Self.chartURI)"><c:chart r:id="rIdChart"/></a:graphicData></a:graphic>\
            </wp:inline></w:drawing></w:r></w:p>
            """
        return try document(
            body: body, extra: ["word/charts/chart1.xml": Data(chart.utf8)],
            relationships: "<Relationship Id=\"rIdChart\" Type=\"\(Self.chartType)\" Target=\"charts/chart1.xml\"/>"
        )
    }

    private func series(_ name: String, _ values: [Double], extra: String = "") -> String {
        let points = values.enumerated().map { "<c:pt idx=\"\($0)\"><c:v>\($1)</c:v></c:pt>" }.joined()
        let categories = ["Speed", "Range", "Comfort", "Price"].prefix(values.count).enumerated()
            .map { "<c:pt idx=\"\($0)\"><c:v>\($1)</c:v></c:pt>" }.joined()
        return """
            <c:ser><c:tx><c:strRef><c:strCache><c:pt idx="0"><c:v>\(name)</c:v></c:pt></c:strCache></c:strRef></c:tx>\(extra)\
            <c:cat><c:strRef><c:strCache><c:ptCount val="\(values.count)"/>\(categories)</c:strCache></c:strRef></c:cat>\
            <c:val><c:numRef><c:numCache><c:ptCount val="\(values.count)"/>\(points)</c:numCache></c:numRef></c:val></c:ser>
            """
    }

    private func chart(_ document: WordDocument) -> (InlineImage, ChartSpec)? {
        for image in images(document) {
            if case .chart(let chart)? = image.object { return (image, chart) }
        }
        return nil
    }

    @Test func externalPieLabels() throws {
        let document = try chartDocument("""
            <c:pieChart>\(series("Share", [1, 1, 1, 97]))
            <c:dLbls><c:dLbl><c:idx val="3"/><c:layout><c:manualLayout>
            <c:xMode val="edge"/><c:x val="0.05"/><c:y val="-0.09"/>
            </c:manualLayout></c:layout><c:leaderLines><c:spPr><a:ln><a:noFill/></a:ln></c:spPr></c:leaderLines></c:dLbl>
            <c:dLblPos val="outEnd"/><c:showPercent val="1"/><c:showLeaderLines val="1"/>
            <c:leaderLines><c:spPr><a:ln w="15875"><a:solidFill><a:srgbClr val="35618D"/></a:solidFill></a:ln></c:spPr></c:leaderLines>
            </c:dLbls></c:pieChart>
            """)
        let (image, spec) = try #require(chart(document))
        let labels = spec.positionedLabels(width: 300, height: 200)
        try #require(labels.count == 4)
        #expect(labels[1].y - labels[0].y > 0.08)
        #expect(labels[2].y - labels[1].y > 0.08)
        #expect(labels[0].leader?.color == "35618D")
        #expect(labels[0].leader?.width == 1.25)
        #expect(labels[3].leader == nil)
        #expect(labels[3].edgeX && labels[3].shiftX == 15 && labels[3].shiftY == -18)
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func categoryDirectionAndSpacing() throws {
        func read(_ direction: String, _ orientation: String) throws -> ChartSpec {
            let document = try chartDocument("""
                <c:barChart><c:barDir val="\(direction)"/><c:grouping val="clustered"/>
                \(series("A", [1, 2]))\(series("B", [3, 4]))
                <c:dLbls><c:showVal val="1"/></c:dLbls><c:gapWidth val="50%"/><c:overlap val="50"/>
                <c:axId val="1"/><c:axId val="2"/></c:barChart>
                <c:catAx><c:axId val="1"/><c:scaling><c:orientation val="\(orientation)"/></c:scaling>
                <c:tickLblPos val="none"/></c:catAx>
                """)
            let (image, spec) = try #require(chart(document))
            #expect(ImageStore().image(for: image, in: document.package) != nil)
            return spec
        }
        let columns = try read("col", "maxMin")
        #expect(columns.categoryLabelInterval == 0)
        #expect(columns.series.first?.barWidth == 0.5)
        #expect(columns.series.map(\.barOffset) == [-0.125, 0.125])
        #expect(columns.dataLabels.map(\.x) == [0.8125, 0.3125, 0.6875, 0.1875])
        let bars = try read("bar", "minMax")
        #expect(bars.dataLabels.map(\.y) == columns.dataLabels.map(\.x))
        let reversed = try read("bar", "maxMin")
        #expect(reversed.dataLabels.first?.y == 0.1875)
    }

    @Test func axisTitles() throws {
        let plot = """
            <c:lineChart>\(series("Sales", [1, 2]))</c:lineChart>
            <c:catAx><c:axPos val="b"/><c:title><c:tx><c:rich><a:p>
            <a:r><a:t>Fiscal </a:t></a:r><a:r><a:t>year</a:t></a:r></a:p></c:rich></c:tx></c:title></c:catAx>
            <c:valAx><c:axPos val="l"/><c:title><c:tx><c:strRef><c:f>A1</c:f>
            <c:strCache><c:pt idx="0"><c:v>Units</c:v></c:pt></c:strCache></c:strRef></c:tx></c:title></c:valAx>
            <c:valAx><c:delete/><c:axPos val="r"/><c:title><c:tx><c:v>Hidden</c:v></c:tx></c:title></c:valAx>
            """
        let document = try chartDocument(plot, legend: #"<c:legend><c:legendPos val="b"/></c:legend>"#)
        let (image, spec) = try #require(chart(document))
        #expect(spec.title == nil)
        #expect(spec.axisTitles.map(\.text) == ["Fiscal year", "Units"])
        let legend = try #require(spec.legendLayout(width: 300, height: 200))
        let layout = try #require(spec.titleLayout(width: 300, height: 200, legendInset: legend.inset))
        #expect(layout.labels[0].y < legend.y)
        #expect(layout.labels[0].y > layout.y + layout.height)
        #expect(layout.labels[1].x < layout.x)
        #expect(layout.labels[1].title.rotation == -90)
        #expect(spec.titleLayout(width: 30, height: 25, legendInset: 0) == nil)
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func pictureMarkers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Web/engine/tests/PictureMarkers.docx"))
        let document = try DOCXReader.document(from: data)
        let (image, spec) = try #require(chart(document))
        let series = try #require(spec.series.first)
        let first = try #require(series.symbol?.picture)
        let second = try #require(series.pointSymbols[1]?.picture)
        #expect(first.chartPath == "word/charts/chart1.xml")
        #expect(first.data != second.data)
        #expect(series.pointSymbols[2]?.picture == nil)
        #expect(series.pointSymbols[3]?.picture == nil)
        let drawn = try #require(ImageStore().image(for: image, in: document.package)?.cgImage)
        let pixels = PageSnapshots.pixels(drawn)
        var yellow = 0, purple = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] > 225 && pixels[i + 1] > 180 && pixels[i + 2] < 70 { yellow += 1 }
            if pixels[i] > 80 && pixels[i] < 120 && pixels[i + 1] < 75 && pixels[i + 2] > 160 { purple += 1 }
        }
        #expect(purple > 50)
        #expect(yellow > purple * 2)
    }

    @Test func smoothSeriesAndGaps() throws {
        func read(_ blanks: String, smooth: Bool = true) throws -> ChartSpec.Series {
            let override = smooth ? "" : #"<c:smooth val="0"/>"#
            let source = """
                <c:ser><c:val><c:numLit><c:ptCount val="4"/>
                <c:pt idx="0"><c:v>1</c:v></c:pt><c:pt idx="1"><c:v>4</c:v></c:pt>
                <c:pt idx="3"><c:v>2</c:v></c:pt></c:numLit></c:val>\(override)</c:ser>
                """
            let document = try chartDocument("<c:lineChart>\(source)<c:smooth/></c:lineChart>",
                                             legend: #"<c:dispBlanksAs val="\#(blanks)"/>"#)
            let (image, spec) = try #require(chart(document))
            #expect(ImageStore().image(for: image, in: document.package) != nil)
            return try #require(spec.series.first)
        }
        let gap = try read("gap")
        #expect(gap.missing == [2])
        #expect(gap.linePath?.map(\.count) == [2, 6])
        let joined = try #require(read("span").linePath)
        #expect(joined.map(\.count) == [2, 6, 6])
        #expect(joined[1][3] == joined[1][5])
        #expect(joined[2][1] == joined[1][5])
        #expect(joined[2][4] == 0.875)
        let zero = try read("zero")
        #expect(zero.missing.isEmpty)
        #expect(zero.linePath?[2][5] == 0)
        let straight = try read("zero", smooth: false)
        #expect(straight.linePath == nil)
    }

    @Test func pointSymbols() throws {
        let style = """
            <c:spPr><a:ln><a:noFill/></a:ln></c:spPr>
            <c:marker><c:symbol val="diamond"/><c:size val="12"/></c:marker>
            <c:dPt><c:idx val="0"/><c:marker><c:symbol val="none"/></c:marker></c:dPt>
            <c:dPt><c:idx val="1"/><c:marker><c:symbol val="triangle"/>
            <c:spPr><a:noFill/><a:ln w="25400"><a:solidFill><a:srgbClr val="258145"/></a:solidFill></a:ln></c:spPr>
            </c:marker></c:dPt>
            """
        for group in ["lineChart", "radarChart"] {
            let data = series("Rate", [1, 3, 2], extra: style)
            let document = try chartDocument("<c:\(group)>\(data)</c:\(group)>")
            let (image, spec) = try #require(chart(document))
            let line = try #require(spec.series.first)
            #expect(line.hideLine)
            #expect(line.symbol?.vertices.count == 4)
            #expect(line.pointSymbols[0]?.name == "none")
            let triangle = try #require(line.pointSymbols[1])
            #expect(triangle.vertices.count == 3 && triangle.size == 12)
            #expect(triangle.hollow && triangle.stroke == 2 && triangle.outline == "258145")
            #expect(ImageStore().image(for: image, in: document.package) != nil)
        }
    }

    @Test func chartHeading() throws {
        let plot = "<c:barChart>\(series("North", [1, 2]))</c:barChart>"
        let title = """
            <c:title><c:tx><c:rich><a:p><a:pPr><a:defRPr sz="1600" b="0"/></a:pPr>
            <a:r><a:t>Revenue </a:t></a:r><a:r><a:rPr b="1" sz="1800"/><a:t>2026</a:t></a:r>
            <a:br/><a:r><a:rPr i="1" sz="900"/><a:t>Millions</a:t></a:r>
            </a:p></c:rich></c:tx><c:overlay val="1"/></c:title>
            """
        let document = try chartDocument(plot, legend: title)
        let (image, spec) = try #require(chart(document))
        let heading = try #require(spec.headingLayout(width: 300, height: 200))
        #expect(heading.inset == 0)
        let runs = heading.lines.flatMap(\.runs)
        #expect(runs.map(\.value) == ["Revenue ", "2026", "Millions"])
        #expect(runs.map(\.font.size) == [16, 18, 9])
        #expect(heading.lines.map(\.advance) == [24, 12])
        #expect(runs.map(\.font.bold) == [false, true, false])
        #expect(runs.last?.font.italic == true)
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func manualLegend() throws {
        let plot = "<c:barChart>\(series("North", [1]))\(series("East", [2]))\(series("South", [3]))</c:barChart>"
        func spec(_ layout: String, _ extra: String = "") throws -> ChartSpec {
            let legend = """
                <c:legend><c:legendPos val="tr"/><c:legendEntry><c:idx val="1"/><c:delete/></c:legendEntry>
                <c:layout><c:manualLayout>\(layout)</c:manualLayout></c:layout>\(extra)</c:legend>
                """
            let document = try chartDocument(plot, legend: legend)
            let (image, spec) = try #require(chart(document))
            #expect(ImageStore().image(for: image, in: document.package) != nil)
            return spec
        }
        let corner = try spec("")
        #expect(corner.legend == .topRight)
        let initial = try #require(corner.legendLayout(width: 400, height: 200))
        #expect(initial.entries.map(\.index) == [0, 2])
        #expect(initial.x + initial.width == 392)
        #expect(initial.y == 8)
        #expect(initial.inset > 0)
        let styled = try spec("", """
            <c:txPr><a:p><a:pPr><a:defRPr sz="1400" b="1"><a:latin typeface="Georgia"/>
              <a:solidFill><a:srgbClr val="235A91"/></a:solidFill></a:defRPr></a:pPr></a:p></c:txPr>
            <c:legendEntry><c:idx val="2"/><c:txPr><a:p><a:pPr>
              <a:defRPr b="0" i="1"><a:solidFill><a:srgbClr val="992244"/></a:solidFill></a:defRPr>
            </a:pPr></a:p></c:txPr></c:legendEntry>
            """)
        let labels = try #require(styled.legendLayout(width: 400, height: 200))
        #expect(labels.height > initial.height && labels.width > initial.width)
        let first = try #require(labels.entries.first?.text)
        let last = try #require(labels.entries.last?.text)
        #expect(first.bold && !first.italic && first.color == "235A91")
        #expect(!last.bold && last.italic && last.color == "992244")
        #expect(last.family == "Georgia" && last.size == 14)
        let shifted = try spec(#"<c:x val="-0.2"/><c:y val="0.1"/>"#, #"<c:overlay val="true"/>"#)
        let relative = try #require(shifted.legendLayout(width: 400, height: 200))
        #expect(relative.x == initial.x - 80)
        #expect(relative.y == initial.y + 20)
        #expect(relative.inset == 0)
        let edges = try spec("""
            <c:xMode val="edge"/><c:yMode val="edge"/><c:wMode val="edge"/><c:hMode val="edge"/>
            <c:x val="0.6"/><c:y val="0.2"/><c:w val="0.9"/><c:h val="0.5"/>
            """)
        let box = try #require(edges.legendLayout(width: 400, height: 200))
        #expect([box.x, box.y, box.width, box.height] == [240, 40, 120, 60])
        let hidden = try spec("", """
            <c:legendEntry><c:idx val="0"/><c:delete val="1"/></c:legendEntry>
            <c:legendEntry><c:idx val="2"/><c:delete val="true"/></c:legendEntry>
            """)
        #expect(hidden.legendLayout(width: 400, height: 200) == nil)
        #expect(hidden.series.count == 3)
    }

    @Test func splitCharts() throws {
        for (mode, parameters, second) in [
            ("pos", #"<c:splitPos val="2"/>"#, [2, 3]),
            ("percent", #"<c:splitPos val="20"/>"#, [1, 3]),
            ("val", #"<c:splitPos val="5.5"/>"#, [1, 3]),
            ("cust", #"<c:custSplit><c:secondPiePt val="0"/><c:secondPiePt val="2"/></c:custSplit>"#, [0, 2]),
        ] {
            for kind in ["pie", "bar"] {
                let document = try chartDocument("""
                    <c:ofPieChart><c:ofPieType val="\(kind)"/>\(series("Parts", [25, 5, 15, 5]))
                    <c:dLbls><c:showPercent/></c:dLbls><c:splitType val="\(mode)"/>\(parameters)
                    <c:secondPieSize val="70"/><c:serLines><c:spPr><a:ln><a:noFill/></a:ln></c:spPr></c:serLines></c:ofPieChart>
                    """)
                let (image, spec) = try #require(chart(document))
                let split = try #require(spec.pieSplit)
                #expect(split.lines.isEmpty)
                #expect(spec.pieFaces.count == 5)
                #expect(spec.pieFaces.suffix(second.count).map(\.index) == second)
                #expect(spec.pieFaces.allSatisfy { $0.points.allSatisfy { (-0.001...1.001).contains($0) } })
                #expect(spec.dataLabels.prefix(4).map(\.text) == ["50%", "10%", "30%", "10%"])
                #expect(ImageStore().image(for: image, in: document.package) != nil)
            }
        }
    }

    @Test func invalidPieSplitsKeepTheOriginalSlices() throws {
        for split in [
            #"<c:splitType val="pos"/><c:splitPos val="2"/>"#,
            #"<c:splitType val="pos"/><c:splitPos val="1e100"/>"#,
            #"<c:splitType val="val"/><c:splitPos val="1"/>"#,
            #"<c:splitType val="cust"/><c:custSplit><c:secondPiePt val="8"/></c:custSplit>"#,
        ] {
            let document = try chartDocument("""
                <c:ofPieChart><c:ofPieType val="pie"/>\(series("Parts", [1, 3]))
                <c:dLbls><c:showPercent/></c:dLbls>\(split)</c:ofPieChart>
                """)
            let spec = try #require(chart(document)?.1)
            #expect(spec.pieSplit == nil)
            #expect(spec.dataLabels.map(\.text) == ["25%", "75%"])
        }
    }

    @Test func projectedPies() throws {
        let offsets = """
            <c:explosion val="10"/><c:dPt><c:idx val="0"/><c:explosion val="25%"/></c:dPt>
            """
        for kind in ["pieChart", "pie3DChart", "doughnutChart"] {
            let rotation = kind == "pie3DChart" ? "" : "<c:firstSliceAng val=\"90\"/>"
            let document = try chartDocument("""
                <c:\(kind)>\(series("Sales", [1, 1], extra: offsets))
                <c:dLbls><c:showPercent/></c:dLbls>\(rotation)</c:\(kind)>
                """)
            let (image, spec) = try #require(chart(document))
            let faces = spec.pieFaces
            let tops = faces.filter { $0.shade == 0 }
            try #require(tops.count == 2)
            #expect(faces.allSatisfy { $0.points.allSatisfy { (0...1).contains($0) } })
            #expect(spec.dataLabels.map(\.text) == ["50%", "50%"])
            if kind == "pie3DChart" {
                #expect(faces.contains { $0.shade > 0 })
                #expect(spec.dataLabels[0].x > 0.8)
                #expect(spec.dataLabels[0].y < 0.5)
            } else {
                #expect(abs(spec.dataLabels[0].x - 0.5) < 0.001)
                #expect(spec.dataLabels[0].y > 0.84)
                #expect(abs(tops[0].points[1] - 0.6) < 0.001)
                #expect(abs(tops[1].points[1] - 0.46) < 0.001)
            }
            #expect(ImageStore().image(for: image, in: document.package) != nil)
        }
    }

    @Test func explodedInnerRing() throws {
        let offsets = """
            <c:explosion val="25"/><c:dPt><c:idx val="1"/><c:explosion val="0"/></c:dPt>
            """
        let document = try chartDocument("""
            <c:doughnutChart>\(series("Inner", [1, 1], extra: offsets))\(series("Outer", [2, 1]))
            <c:holeSize val="30"/></c:doughnutChart>
            """)
        let spec = try #require(chart(document)?.1)
        let faces = spec.pieFaces
        try #require(faces.count == 4)
        func distances(_ face: ChartSpec.PieFace) -> [Double] {
            stride(from: 0, to: face.points.count, by: 2).map { i in
                hypot(face.points[i] - 0.5, face.points[i + 1] - 0.5)
            }
        }
        let inner = try #require(distances(faces[0]).max())
        let outer = try #require(distances(faces[2]).min())
        #expect(inner <= outer + 0.0001)
        #expect(abs(inner - 0.36) < 0.0001)
        #expect(abs((distances(faces[1]).max() ?? 0) - 0.26) < 0.0001)
    }

    @Test func concentricDoughnuts() throws {
        func render(_ outer: [Double]) throws -> Data {
            let document = try chartDocument("""
                <c:doughnutChart>\(series("Inner", [1, 3]))\(series("Outer", outer))<c:holeSize val="30"/></c:doughnutChart>
                """)
            let (image, spec) = try #require(chart(document))
            #expect(spec.ringRadii.map { Int(($0 * 100).rounded()) } == [30, 65, 100])
            return try #require(ImageStore().image(for: image, in: document.package)?.pngData())
        }
        let first = try render([1, 2])
        let second = try render([2, 1])
        #expect(first != second)
    }

    @Test func categoryAnnotations() throws {
        let extra = """
            <c:errBars><c:errDir val="x"/><c:errValType val="stdDev"/><c:val val="1"/></c:errBars>
            <c:trendline><c:trendlineType val="movingAvg"/><c:period val="2"/></c:trendline>
            """
        let document = try chartDocument("""
            <c:barChart><c:barDir val="bar"/>\(series("Sample", [1, 2, 3], extra: extra))</c:barChart>
            """)
        let (image, spec) = try #require(chart(document))
        let lines = try #require(spec.series.first?.segments)
        try #require(lines.count == 4)
        for (index, expected) in [(1, [0.5, 0.25, 0.5, 0.75]), (3, [0.5, 0.375, 2.5 / 3, 0.625])] {
            #expect(lines[index].count == 4)
            #expect(zip(lines[index], expected).allSatisfy { abs($0 - $1) < 1e-10 })
        }
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func trendFits() throws {
        func samples(_ type: String, _ values: [Double], extra: String = "") throws -> [ChartTrend.Point] {
            let xml = "<trendline><trendlineType val=\"\(type)\"/>\(extra)</trendline>"
            let trend = try XMLLite.parse(Data(xml.utf8))
            let points = values.enumerated().map { ChartSpec.Marker(index: $0, x: Double($0 + 1), y: $1, size: 1) }
            return ChartTrend.samples(trend, points: points, domain: 0...5, curved: false)
        }
        for (type, values) in [("exp", [2, 4, 8]), ("power", [1, 4, 9]), ("poly", [1, 4, 9]),
                               ("log", [0, log(2.0), log(3.0)])] {
            let points = try samples(type, values)
            let middle = try #require(points.first(where: { $0.x == 2 }))
            #expect(abs(middle.y - values[1]) < 1e-8)
        }
        let forecast = try samples("linear", [3, 5, 7], extra: "<intercept val=\"1\"/><forward val=\"2\"/>")
        let projected = try #require(forecast.last)
        #expect(abs(projected.y - 11) < 1e-10)
        #expect(try samples("poly", [1, 2], extra: "<order val=\"6\"/>").isEmpty)
        #expect(try samples("exp", [-1, 0, 1]).isEmpty)
    }

    @Test func contourThroughExactSamples() throws {
        let document = try chartDocument("""
            <c:surfaceChart><c:wireframe val="1"/>
            \(series("A", [0, 4, 0]))\(series("B", [4, 8, 4]))\(series("C", [0, 4, 0]))
            <c:axId val="7"/></c:surfaceChart>
            <c:valAx><c:axId val="7"/><c:majorUnit val="4"/></c:valAx>
            """)
        let surface = try #require(chart(document)?.1.surface)
        var counts: [[Double]: Int] = [:]
        for mark in surface.marks {
            counts[Array(mark.points.prefix(2)), default: 0] += 1
            counts[Array(mark.points.suffix(2)), default: 0] += 1
        }
        #expect(counts.count == 6)
        #expect(counts.values.allSatisfy { $0 == 2 })
    }

    @Test func seriesGradient() throws {
        let ink = """
            <c:spPr><a:gradFill><a:gsLst>
            <a:gs pos="0"><a:srgbClr val="102030"/></a:gs>
            <a:gs pos="100000"><a:srgbClr val="3070FF"><a:alpha val="60000"/></a:srgbClr></a:gs>
            </a:gsLst><a:lin ang="2700000" scaled="1"/></a:gradFill></c:spPr>
            """
        let overrides = """
            <c:dPt><c:idx val="1"/><c:spPr><a:solidFill><a:srgbClr val="FF0000"/></a:solidFill></c:spPr></c:dPt>
            <c:dPt><c:idx val="2"/>\(ink.replacingOccurrences(of: "102030", with: "00FF00"))</c:dPt>
            """
        let bars = series("Sales", [5, 6, 7], extra: ink + overrides)
        let document = try chartDocument("<c:barChart><c:barDir val=\"col\"/>\(bars)</c:barChart>")
        let (image, spec) = try #require(chart(document))
        let data = try #require(spec.series.first)
        #expect(data.gradient(at: 0)?.kind == .linear(angle: 45, scaled: true))
        #expect(data.gradient(at: 0)?.stops.last?.alpha == 0.6)
        #expect(data.gradient(at: 1) == nil)
        #expect(data.pointColorsHex[1] == "FF0000")
        #expect(data.gradient(at: 2)?.stops.first?.colorHex == "00FF00")
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures.isEmpty)
        let drawn = try #require(ImageStore().image(for: image, in: document.package)?.cgImage)
        let pixels = PageSnapshots.pixels(drawn)
        func channel(_ x: Int, _ y: Int, _ component: Int) -> Int {
            Int(pixels[4 * (y * drawn.height / 200 * drawn.width + x * drawn.width / 300) + component])
        }
        #expect(channel(78, 160, 2) > channel(78, 90, 2) + 40)
        #expect(channel(162, 100, 0) > 240)
        #expect(channel(162, 100, 2) < 15)
        #expect(channel(246, 85, 1) > channel(246, 85, 0) + 60)
    }

    @Test func pointLabels() throws {
        let labels = """
            <c:dLbls><c:dLbl><c:idx val="1"/><c:delete val="1"/></c:dLbl>
            <c:dLbl><c:idx val="2"/><c:showCatName val="0"/><c:showPercent/></c:dLbl>
            <c:numFmt formatCode="0.0%"/><c:showCatName/></c:dLbls>
            """
        let document = try chartDocument("<c:pieChart>\(series("Share", [2, 1, 1]))\(labels)</c:pieChart>")
        let spec = try #require(chart(document)?.1)
        #expect(spec.dataLabels.map(\.text) == ["Speed", "25.0%"])
        #expect(spec.dataLabels[0].x > 0.5)
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures.isEmpty)
    }

    @Test func formattedAxis() throws {
        let document = try chartDocument("""
            <c:barChart><c:barDir val="col"/>\(series("Amounts", [-1000, 1000]))<c:axId val="1"/></c:barChart>
            <c:valAx><c:axId val="1"/><c:numFmt formatCode="$#,##0.00;($#,##0.00)"/></c:valAx>
            """)
        let spec = try #require(chart(document)?.1)
        #expect(spec.yTickLabels == ["($1,000.00)", "($500.00)", "$0.00", "$500.00", "$1,000.00"])
    }

    @Test func stackedLabels() throws {
        let document = try chartDocument("""
            <c:barChart><c:barDir val="bar"/><c:grouping val="percentStacked"/>
            \(series("First", [1]))\(series("Second", [3]))
            <c:dLbls><c:showVal/></c:dLbls></c:barChart>
            """)
        let spec = try #require(chart(document)?.1)
        #expect(spec.dataLabels.map(\.text) == ["1", "3"])
        #expect(spec.dataLabels.map(\.x) == [0.125, 0.625])
    }

    @Test(arguments: ["DepthCharts", "SolidCharts"])
    func keepProjectedChartPartsWhenEditingText(_ name: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Web/engine/tests/\(name).docx"))
        let parts = try ZipArchive.entries(in: data)
        var document = try DOCXReader.document(from: data)
        var paragraph = try #require(document.body.first?.paragraphs.first)
        paragraph.inlines = [Inline(.text("After"))]
        document.body[0] = .paragraph(paragraph)
        let saved = try Fixtures.written(document)
        #expect(Fixtures.text(saved, "word/document.xml").contains("After"))
        for i in 1...4 {
            let part = "word/charts/chart\(i).xml"
            let original = try #require(parts[part])
            #expect(saved[part] == original)
        }
        let reopened = try DOCXReader.document(fromParts: saved)
        let charts = images(reopened).compactMap { image -> ChartSurface? in
            guard case .chart(let spec) = image.object else { return nil }
            return spec.surface
        }
        try #require(charts.count == 4)
        if name == "DepthCharts" {
            #expect(charts[1].labels.contains { $0.text == "-2" && $0.y > 0 })
        } else {
            let caps = charts.map { $0.marks.filter { $0.points.count > 8 }.count }
            #expect(caps == [4, 3, 4, 0])
            #expect(charts[0].marks.contains { $0.points.count == 6 })
            #expect(charts[3].marks.allSatisfy { $0.points.count <= 8 })
        }
    }

    @Test func projectedCharts() throws {
        for group in ["bar3DChart", "line3DChart", "area3DChart"] {
            func drawing(_ gap: Int) throws -> ChartSurface {
                let document = try chartDocument("""
                    <c:\(group)><c:grouping val="standard"/>
                    \(series("Near", [1, 4, 3]))\(series("Far", [2, 4, 6]))
                    <c:gapDepth val="\(gap)"/></c:\(group)>
                    """)
                let (image, spec) = try #require(chart(document))
                let surface = try #require(spec.surface)
                #expect(surface.ranges == ["Near", "Far"])
                #expect(surface.marks.contains { $0.points.count == 8 })
                #expect(surface.marks.allSatisfy { surface.colors.indices.contains($0.band) })
                #expect(ImageStore().image(for: image, in: document.package) != nil)
                return surface
            }
            let wide = try drawing(0)
            let narrow = try drawing(200)
            #expect(wide.marks != narrow.marks)
        }
    }

    @Test func surfaceCharts() throws {
        for group in ["surfaceChart", "surface3DChart"] {
            for wire in [0, 1] {
                let document = try chartDocument("""
                    <c:\(group)><c:wireframe val="\(wire)"/>
                    \(series("Near", [0, 2, 4]))\(series("Far", [2, 4, 6]))
                    <c:bandFmts><c:bandFmt><c:idx val="1"/><c:spPr><a:solidFill>
                    <a:srgbClr val="77BBCC"/></a:solidFill></c:spPr></c:bandFmt></c:bandFmts>
                    <c:axId val="7"/></c:\(group)>
                    <c:valAx><c:axId val="7"/><c:majorUnit val="2"/></c:valAx>
                    """, legend: "<c:legend><c:legendPos val=\"b\"/></c:legend>")
                let (image, spec) = try #require(chart(document))
                let surface = try #require(spec.surface)
                #expect(surface.colors[1] == "77BBCC")
                #expect(surface.ranges == ["0–2", "2–4", "4–6"])
                #expect(!surface.marks.isEmpty)
                #expect(surface.marks.allSatisfy { (wire == 1) == ($0.points.count == 4) })
                #expect(surface.marks.flatMap(\.points).allSatisfy { (-0.001...1.001).contains($0) })
                #expect(ImageStore().image(for: image, in: document.package) != nil)
            }
        }
    }

    @Test func stockWithAndWithoutOpen() throws {
        for includeOpen in [false, true] {
            let open = includeOpen ? series("Open", [2, 6]) : ""
            let document = try chartDocument("""
                <c:stockChart>\(open)\(series("High", [8, 7]))\(series("Low", [1, 3]))\(series("Close", [6, 4]))
                <c:hiLowLines/><c:axId val="1"/><c:axId val="2"/></c:stockChart>
                <c:valAx><c:axId val="2"/><c:scaling><c:orientation val="maxMin"/></c:scaling></c:valAx>
                """)
            let (image, spec) = try #require(chart(document))
            #expect(spec.kind == .stock)
            #expect(spec.candles.count == 2)
            let first = try #require(spec.candles.first)
            #expect(first.high == 0 && first.low == 0.875 && first.close == 0.25)
            #expect(first.open == (includeOpen ? 0.75 : nil))
            #expect(first.fill == "FFFFFF")
            #expect(ImageStore().image(for: image, in: document.package) != nil)
        }
    }

    @Test func stackedAreaAndLine() throws {
        let document = try chartDocument("""
            <c:areaChart><c:grouping val="percentStacked"/>
            \(series("A", [2, 3, 0, 1e308]))\(series("B", [6, 1, 0, 1e308]))
            <c:axId val="1"/><c:axId val="2"/></c:areaChart>
            <c:lineChart><c:grouping val="stacked"/>
            \(series("C", [2, 1, 3, 0]))\(series("D", [2, 1, 1, 1]))
            <c:axId val="1"/><c:axId val="3"/></c:lineChart>
            <c:valAx><c:axId val="2"/></c:valAx><c:valAx><c:axId val="3"/></c:valAx>
            """)
        let (image, spec) = try #require(chart(document))
        #expect(spec.percentAxis && !spec.secondaryPercentAxis)
        #expect(spec.yTicks == [0, 0.25, 0.5, 0.75, 1])
        #expect(spec.secondaryTicks == [0, 1, 2, 3, 4])
        #expect(spec.series[1].spans == [[0.25, 1], [0.75, 1], [0, 0], [0.5, 1]])
        #expect(spec.series[3].spans == [[0.5, 1], [0.25, 0.5], [0.75, 1], [0, 0.25]])
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func signedSecondaryAxes() throws {
        let document = try chartDocument("""
            <c:barChart><c:barDir val="col"/><c:grouping val="stacked"/>
            \(series("Sales", [-2, 4]))\(series("Other", [-3, 1]))
            <c:axId val="1"/><c:axId val="2"/></c:barChart>
            <c:lineChart>\(series("Rate", [25, 75]))<c:axId val="1"/><c:axId val="3"/></c:lineChart>
            <c:valAx><c:axId val="3"/><c:scaling><c:orientation val="maxMin"/><c:max val="100"/></c:scaling></c:valAx>
            <c:valAx><c:axId val="2"/></c:valAx>
            """)
        let (image, spec) = try #require(chart(document))
        #expect(spec.yTicks == [-5, -2.5, 0, 2.5, 5])
        #expect(spec.secondaryTicks == [100, 75, 50, 25, 0])
        #expect(spec.series[1].spans == [[0.3, 0], [0.9, 1]])
        #expect(spec.series[2].spans == [[1, 0.75], [1, 0.25]])
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func independentAxisIntervals() throws {
        let document = try chartDocument("""
            <c:barChart>\(series("Sales", [-5, 5]))<c:axId val="1"/></c:barChart>
            <c:lineChart>\(series("Rate", [25, 75]))<c:axId val="2"/></c:lineChart>
            <c:valAx><c:axId val="1"/><c:majorUnit val="2"/></c:valAx>
            <c:valAx><c:axId val="2"/><c:scaling><c:orientation val="maxMin"/><c:max val="100"/></c:scaling>
            <c:majorUnit val="30"/></c:valAx>
            """)
        let (image, spec) = try #require(chart(document))
        #expect(spec.yTicks == [-6, -4, -2, 0, 2, 4, 6])
        #expect(spec.secondaryTicks == [90, 60, 30, 0])
        #expect(spec.secondaryTickPositions.map { Int(($0 * 100).rounded()) } == [10, 40, 70, 100])
        #expect(spec.series[1].spans == [[1, 0.75], [1, 0.25]])
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test func fractionalAndInvalidIntervals() throws {
        for unit in ["0.1", "1e-300", "-1", "NaN", "0"] {
            let document = try chartDocument("""
                <c:barChart>\(series("Measurements", [-0.3, 0.3]))<c:axId val="1"/></c:barChart>
                <c:valAx><c:axId val="1"/><c:majorUnit val="\(unit)"/></c:valAx>
                """)
            let spec = try #require(chart(document)?.1)
            #expect(spec.yTicks.count == (unit == "0.1" ? 7 : 5))
            #expect(spec.yTicks.contains(0))
            #expect(spec.yTickPositions.allSatisfy { (0...1).contains($0) })
        }
    }

    @Test func customScatterAxes() throws {
        let document = try chartDocument("""
        <c:scatterChart><c:ser>
        <c:xVal><c:numLit><c:pt idx="0"><c:v>3</c:v></c:pt><c:pt idx="1"><c:v>8</c:v></c:pt></c:numLit></c:xVal>
        <c:yVal><c:numLit><c:pt idx="0"><c:v>10</c:v></c:pt><c:pt idx="1"><c:v>0</c:v></c:pt></c:numLit></c:yVal>
        </c:ser><c:axId val="2"/><c:axId val="1"/></c:scatterChart>
        <c:valAx><c:axId val="1"/><c:scaling><c:logBase val="10"/><c:min val="1"/><c:max val="100"/></c:scaling></c:valAx>
        <c:valAx><c:axId val="2"/><c:scaling><c:orientation val="maxMin"/><c:min val="2"/><c:max val="6"/></c:scaling></c:valAx>
        """)
        let (_, spec) = try #require(chart(document))
        #expect(spec.xTicks == [6, 5, 4, 3, 2])
        #expect(spec.yTicks == [1, 10, 100])
        #expect(spec.yTickPositions == [0, 0.5, 1])
        let point = try #require(spec.series.first?.markers.first)
        #expect(spec.series[0].markers.count == 1)
        #expect(abs(point.x - 0.75) < 0.0001)
        #expect(abs(point.y - 0.5) < 0.0001)
    }

    @Test func bubbleCoordinates() throws {
        let plot = """
        <c:bubbleChart><c:ser>
        <c:xVal><c:numLit><c:pt idx="0"><c:v>-2</c:v></c:pt><c:pt idx="2"><c:v>0</c:v></c:pt>
        <c:pt idx="3"><c:v>6</c:v></c:pt></c:numLit></c:xVal>
        <c:yVal><c:numRef><c:numCache><c:pt idx="0"><c:v>8</c:v></c:pt><c:pt idx="1"><c:v>100</c:v></c:pt>
        <c:pt idx="2"><c:v>2</c:v></c:pt><c:pt idx="3"><c:v>4</c:v></c:pt></c:numCache></c:numRef></c:yVal>
        <c:bubbleSize><c:numLit><c:pt idx="3"><c:v>4</c:v></c:pt><c:pt idx="0"><c:v>1</c:v></c:pt>
        <c:pt idx="2"><c:v>9</c:v></c:pt></c:numLit></c:bubbleSize></c:ser></c:bubbleChart>
        """
        let document = try chartDocument(plot)
        let (image, spec) = try #require(chart(document))
        #expect(spec.kind == .bubble)
        #expect(spec.xTicks == [-2, 0, 2, 4, 6])
        #expect(spec.yTicks == [0, 2, 4, 6, 8])
        let markers = spec.series[0].markers
        #expect(markers.map(\.index) == [0, 2, 3])
        #expect(markers.map(\.x) == [0, 0.25, 1])
        #expect(markers.map(\.y) == [1, 0.25, 0.5])
        #expect(markers.map(\.size) == [1.0 / 3, 1, 2.0 / 3])
        let drawn = try #require(ImageStore().image(for: image, in: document.package)?.cgImage)
        let pixels = PageSnapshots.pixels(drawn)
        func blue(_ x: Double, _ y: Double) -> Bool {
            let i = 4 * (Int(y * Double(drawn.height) / 200) * drawn.width + Int(x * Double(drawn.width) / 300))
            return Int(pixels[i + 2]) > Int(pixels[i]) + 60
        }
        #expect(blue(53, 23))
        #expect(blue(106, 126))
        #expect(blue(116, 126))
        #expect(!blue(63, 23))
        #expect(blue(265, 92))
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(chart(saved)?.1 == spec)
    }

    @Test("A radar chart is read and drawn, its legend where the document puts it")
    func radar() throws {
        let document = try chartDocument(
            "<c:radarChart><c:radarStyle val=\"marker\"/>\(series("A", [4, 3, 5, 2]))\(series("B", [2, 5, 3, 4]))</c:radarChart>",
            legend: "<c:legend><c:legendPos val=\"r\"/><c:overlay val=\"0\"/></c:legend>"
        )
        let (image, chart) = try #require(chart(document))
        #expect(chart.kind == .radar)
        #expect(chart.series.map(\.name) == ["A", "B"])
        #expect(chart.categories == ["Speed", "Range", "Comfort", "Price"])
        #expect(chart.legend == .right)
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures.isEmpty)
        let drawn = try #require(ImageStore().image(for: image, in: document.package))
        #expect(drawn.size == CGSize(width: 300, height: 200))
    }

    @Test("A combined chart draws its line over its columns")
    func combined() throws {
        let document = try chartDocument("""
            <c:barChart><c:barDir val="col"/><c:grouping val="clustered"/>\(series("Sales", [4, 7, 2]))\
            <c:axId val="1"/><c:axId val="2"/></c:barChart>\
            <c:lineChart><c:grouping val="standard"/>\(series("Target", [5, 5, 5], extra: "<c:spPr><a:ln><a:solidFill><a:srgbClr val=\"FF0000\"/></a:solidFill></a:ln></c:spPr>"))\
            <c:axId val="1"/><c:axId val="2"/></c:lineChart>
            """)
        let (image, chart) = try #require(chart(document))
        #expect(chart.kind == .column)
        #expect(chart.series.map(\.kind) == [nil, .line])
        #expect(chart.series[1].colorHex == "FF0000")
        // No legend element, no legend.
        #expect(chart.legend == nil)
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures.isEmpty)
        #expect(ImageStore().image(for: image, in: document.package) != nil)
    }

    @Test("A pie's slices keep their own colours")
    func pieColours() throws {
        let slices = """
            <c:dPt><c:idx val="0"/><c:spPr><a:solidFill><a:srgbClr val="112233"/></a:solidFill></c:spPr></c:dPt>\
            <c:dPt><c:idx val="2"/><c:spPr><a:solidFill><a:srgbClr val="445566"/></a:solidFill></c:spPr></c:dPt>
            """
        let document = try chartDocument("<c:pieChart><c:varyColors val=\"1\"/>\(series("Share", [1, 2, 3], extra: slices))</c:pieChart>")
        let (_, chart) = try #require(chart(document))
        #expect(chart.series[0].pointColorsHex == [0: "112233", 2: "445566"])
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures.isEmpty)
    }

    @Test("What a chart has that is drawn more simply is noticed", arguments: [
        "<c:bar3DChart><c:barDir val=\"col\"/>SERIES</c:bar3DChart>",
        "<c:barChart><c:barDir val=\"col\"/>SERIES<c:dLbls><c:txPr/><c:showVal val=\"1\"/></c:dLbls></c:barChart>",
        "<c:bubbleChart>SERIES</c:bubbleChart>",
        "<c:lineChart>SERIES_TREND</c:lineChart>",
    ])
    func simplifiedCharts(plot: String) throws {
        let plot = plot
            .replacingOccurrences(of: "SERIES_TREND", with: series("A", [1, 2, 3], extra: "<c:trendline><c:trendlineType val=\"linear\"/></c:trendline>"))
            .replacingOccurrences(of: "SERIES", with: series("A", [1, 2, 3]))
        let document = try chartDocument(plot)
        #expect(chart(document) != nil)
        #expect(document.unsupportedFeatures.drawnDifferentlyFeatures == [.simplifiedObjects])
    }
}
