import Foundation

/// Reads the drawings that are not pictures — shapes and text boxes, charts,
/// SmartArt diagrams — into descriptions Libretto can draw.
public enum DrawingObjectReader: Sendable {
    public static let shapeURI = "http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
    public static let groupURI = "http://schemas.microsoft.com/office/word/2010/wordprocessingGroup"
    public static let chartURI = "http://schemas.openxmlformats.org/drawingml/2006/chart"
    public static let diagramURI = "http://schemas.openxmlformats.org/drawingml/2006/diagram"
    public static let diagramDrawingType = "http://schemas.microsoft.com/office/2007/relationships/diagramDrawing"

    /// The parts a drawing may refer to: charts' and diagrams'.
    public struct Package: Sendable {
        public var parts: [String: Data]
        public var relationships: [String: DocumentPackage.Relationship]
        public var documentPath: String

        public func part(_ id: String) -> XMLElement? {
            part(data: id).flatMap { try? XMLLite.parse($0) }
        }

        func chart(_ id: String) -> ChartSpec? {
            guard let relationship = relationships[id], let root = part(id) else { return nil }
            let path = DOCXPaths.resolve(relationship.target, relativeTo: documentPath)
            let links = DOCXReader.relationships(at: DOCXPaths.relationshipsPath(for: path), in: parts)
            let local = Package(parts: parts, relationships: links, documentPath: path)
            return DrawingObjectReader.chart(root, package: local)
        }

        func diagramDrawing(for model: String, data: XMLElement) -> XMLElement? {
            guard let relationship = relationships[model], !relationship.isExternal else { return nil }
            let path = DOCXPaths.resolve(relationship.target, relativeTo: documentPath)
            let links = DOCXReader.relationships(at: DOCXPaths.relationshipsPath(for: path), in: parts)
            let id = DrawingObjectReader.descendant("dataModelExt", in: data)?.attribute("relId")
            let local = Package(parts: parts, relationships: links, documentPath: path)
            if let id {
                if links[id]?.type == diagramDrawingType, let drawing = local.part(id) { return drawing }
                if relationships[id]?.type == diagramDrawingType, let drawing = part(id) { return drawing }
            }
            let candidates = links.filter { $0.value.type == diagramDrawingType && !$0.value.isExternal }
            guard candidates.count == 1, let key = candidates.first?.key else { return nil }
            return local.part(key)
        }

        public func part(data id: String) -> Data? {
            guard let relationship = relationships[id], !relationship.isExternal else { return nil }
            return parts[DOCXPaths.resolve(relationship.target, relativeTo: documentPath)]
        }

        public init(parts: [String: Data], relationships: [String: DocumentPackage.Relationship], documentPath: String) {
            self.parts = parts
            self.relationships = relationships
            self.documentPath = documentPath
        }
    }

    /// How a shape's text is read: a text box's `w:txbxContent` into paragraphs
    /// in their formatting, and the text a linked box shows, with the boxes it runs through.
    public struct TextReader {
        public var paragraphs: (XMLElement) -> [ShapeParagraph]
        public var linked: (XMLElement) -> (content: XMLElement, flow: LinkedText)?

        public init(
            paragraphs: @escaping (XMLElement) -> [ShapeParagraph],
            linked: @escaping (XMLElement) -> (content: XMLElement, flow: LinkedText)? = { _ in nil }
        ) {
            self.paragraphs = paragraphs
            self.linked = linked
        }
    }

    /// A document's linked text boxes, by the `id` their `wps:txbx` and `wps:linkedTxbx` share:
    /// the text that runs through them, and each box's text area, by its place (`seq`) in the run.
    public static func textBoxChains(in root: XMLElement) -> [String: (content: XMLElement?, areas: [Int: ShapeFrame])] {
        textBoxColumns(in: root, split: false).mapValues { ($0.content, $0.areas.compactMapValues { $0.first }) }
    }

    static func textBoxColumns(in root: XMLElement, split: Bool = true) -> [String: (content: XMLElement?, areas: [Int: [ShapeFrame]])] {
        func textArea(of wsp: XMLElement) -> [ShapeFrame] {
            DrawingObjectReader.textArea(of: wsp, split: split)
        }
        var chains: [String: (content: XMLElement?, areas: [Int: [ShapeFrame]])] = [:]
        for wsp in descendants("wsp", in: root) {
            if let box = wsp.firstChild(named: "txbx"), let id = box.attribute("id") {
                chains[id, default: (nil, [:])].content = box.firstChild(named: "txbxContent")
                chains[id, default: (nil, [:])].areas[0] = textArea(of: wsp)
            } else if let link = wsp.firstChild(named: "linkedTxbx"), let id = link.attribute("id"),
                      let place = link.attribute("seq").flatMap({ Int($0) }) {
                chains[id, default: (nil, [:])].areas[place] = textArea(of: wsp)
            }
        }
        return chains
    }

    /// How large a shape's text area is, in points: its frame, or its drawing's, less its insets.
    static func textArea(of wsp: XMLElement, split: Bool) -> [ShapeFrame] {
        var width = 0.0, height = 0.0
        if let transform = wsp.firstChild(named: "spPr")?.firstChild(named: "xfrm") {
            (_, _, width, height) = frame(transform)
        }
        var ancestor = wsp.parent
        while width <= 0 || height <= 0, let container = ancestor {
            if container.name == "anchor" || container.name == "inline", let extent = container.firstChild(named: "extent") {
                width = Double(extent.attribute("cx") ?? "") ?? 0
                height = Double(extent.attribute("cy") ?? "") ?? 0
                break
            }
            ancestor = container.parent
        }
        var shape = ShapeSpec()
        if let body = wsp.firstChild(named: "bodyPr") { readBody(body, into: &shape) }
        let insets = shape.textInsets ?? .word
        width = max(1, width / 12_700 - insets.left - insets.right)
        height = max(1, height / 12_700 - insets.top - insets.bottom)
        if shape.textDirection != .horizontal { swap(&width, &height) }
        if !split { shape.textColumns = 1 }
        return shape.columnFrames(width: width, height: height)
    }

    /// The object an `wp:inline` or `wp:anchor` holds, if it is one Libretto can draw;
    /// its shapes' text in its formatting, if there is a `text` reader to read it.
    public static func object(in container: XMLElement, package: Package, text: TextReader? = nil) -> DrawingObject? {
        guard let data = descendant("graphicData", in: container) else { return nil }
        switch data.attribute("uri") {
        case shapeURI?:
            return data.firstChild(named: "wsp").map { .shape(shape($0, text: text)) }
        case groupURI?:
            return data.firstChild(named: "wgp").flatMap { group($0, package: package, text: text) }.map { .group($0) }
        case chartURI?:
            guard let id = data.firstChild(named: "chart")?.attribute("id") else { return nil }
            return package.chart(id).map { .chart($0) }
        case diagramURI?:
            guard let ids = data.firstChild(named: "relIds"), let model = ids.attribute("dm"),
                  let dataPart = package.part(model) else { return nil }
            if let drawing = package.diagramDrawing(for: model, data: dataPart) {
                let tree = descendant("spTree", in: drawing) ?? drawing
                if let canvas = group(tree) { return .group(canvas) }
                let cached = members(tree, mapping: GroupMapping(), centerX: 0, centerY: 0)
                if !cached.isEmpty { return .diagram(cached) }
            }
            let layout = ids.attribute("lo").flatMap { package.part($0) }
            let colors = ids.attribute("cs").flatMap { package.part($0) }
            let shapes = DiagramLayout.shapes(data: dataPart, layout: layout, colors: colors)
            return shapes.isEmpty ? nil : .diagram(shapes)
        default:
            return nil
        }
    }

    // MARK: - Shapes

    public static func shape(_ wsp: XMLElement, text: TextReader? = nil) -> ShapeSpec {
        var shape = ShapeSpec()
        let properties = wsp.firstChild(named: "spPr")
        let style = wsp.firstChild(named: "style")
        read(properties: properties, style: style, into: &shape)
        // A linked box shows its part of the text that runs through the boxes it is linked to.
        let linked = text?.linked(wsp)
        shape.linkedText = linked?.flow
        if let content = linked?.content ?? descendant("txbxContent", in: wsp) {
            shape.isTextBox = true
            shape.text = content.children(named: "p").map { HeaderFooterReader.plainText(of: $0) }.joined(separator: "\n")
            if let rPr = descendant("rPr", in: content) {
                shape.textColorHex = rPr.firstChild(named: "color")?.attribute("val").flatMap { $0 == "auto" ? nil : $0.uppercased() }
                shape.fontSize = rPr.firstChild(named: "sz")?.attribute("val").flatMap(Double.init).map { $0 / 2 }
            }
            // In its own formatting, where its paragraphs read as the text does.
            if let paragraphs = text?.paragraphs(content), !paragraphs.isEmpty,
               paragraphs.map(\.text).joined(separator: "\n") == shape.text {
                shape.paragraphs = paragraphs
            }
        }
        if let body = wsp.firstChild(named: "bodyPr") { readBody(body, into: &shape) }
        if shape.linkedText != nil || shape.textColumns > 1 { shape.textInsets = shape.textInsets ?? .word }
        shape.originalText = shape.text
        shape.originalFillHex = shape.fillHex
        shape.originalLineHex = shape.lineHex
        return shape
    }

    /// Where a shape's text sits, and how far in from its edges.
    static func readBody(_ body: XMLElement, into shape: inout ShapeSpec) {
        if let count = body.attribute("numCol").flatMap(Int.init), (2...16).contains(count) {
            shape.textColumns = count
            shape.textColumnGap = Double(body.attribute("spcCol").flatMap(UInt32.init) ?? 0) / 12_700
            shape.rightToLeftColumns = ["1", "true", "on"].contains(body.attribute("rtlCol") ?? "")
        }
        shape.textAnchor = body.attribute("anchor").flatMap(ShapeSpec.TextAnchor.init(rawValue:))
        switch body.attribute("vert") {
        case "vert"?, "eaVert"?: shape.textDirection = .down
        case "vert270"?: shape.textDirection = .up
        default: shape.textDirection = .horizontal
        }
        let names = ["lIns", "tIns", "rIns", "bIns"]
        if names.contains(where: { body.attribute($0) != nil }) {
            let word = ShapeInsets.word
            let defaults = [word.left, word.top, word.right, word.bottom]
            let values = zip(names, defaults).map { name, fallback in
                body.attribute(name).flatMap(Double.init).map { max(0, $0) / 12_700 } ?? fallback
            }
            shape.textInsets = ShapeInsets(left: values[0], top: values[1], right: values[2], bottom: values[3])
        }
    }

    // MARK: - Groups

    /// A point in a group's own units and where it is in its parent's: `x' = scale × x + offset`.
    struct GroupMapping {
        var scaleX = 1.0, offsetX = 0.0, scaleY = 1.0, offsetY = 0.0

        /// A frame in this group's units, in its parent's.
        func frame(x: Double, y: Double, width: Double, height: Double) -> (x: Double, y: Double, width: Double, height: Double) {
            (scaleX * x + offsetX, scaleY * y + offsetY, scaleX * width, scaleY * height)
        }

        /// A group within this one, whose `a:xfrm` sets its children's units (`chOff`, `chExt`)
        /// into the frame it has in this one's (`off`, `ext`).
        func child(_ transform: XMLElement?) -> GroupMapping {
            guard let transform else { return self }
            let (x, y, width, height) = DrawingObjectReader.frame(transform)
            let childX = number(transform.firstChild(named: "chOff"), "x") ?? x
            let childY = number(transform.firstChild(named: "chOff"), "y") ?? y
            let childWidth = number(transform.firstChild(named: "chExt"), "cx") ?? width
            let childHeight = number(transform.firstChild(named: "chExt"), "cy") ?? height
            let inner = GroupMapping(
                scaleX: childWidth > 0 ? width / childWidth : 1, offsetX: x - childX * (childWidth > 0 ? width / childWidth : 1),
                scaleY: childHeight > 0 ? height / childHeight : 1, offsetY: y - childY * (childHeight > 0 ? height / childHeight : 1)
            )
            return GroupMapping(
                scaleX: scaleX * inner.scaleX, offsetX: scaleX * inner.offsetX + offsetX,
                scaleY: scaleY * inner.scaleY, offsetY: scaleY * inner.offsetY + offsetY
            )
        }

        private func number(_ element: XMLElement?, _ name: String) -> Double? {
            element?.attribute(name).flatMap(Double.init)
        }
    }

    /// An `a:xfrm`'s offset and extent, in EMUs.
    static func frame(_ transform: XMLElement) -> (x: Double, y: Double, width: Double, height: Double) {
        func value(_ element: XMLElement?, _ name: String) -> Double { element?.attribute(name).flatMap(Double.init) ?? 0 }
        let offset = transform.firstChild(named: "off")
        let extent = transform.firstChild(named: "ext")
        return (value(offset, "x"), value(offset, "y"), value(extent, "cx"), value(extent, "cy"))
    }

    /// A `wpg:wgp`'s shapes, those of the groups within it too, each framed in points
    /// from the group's corner by its children's offset and extent (`chOff`, `chExt`).
    public static func group(_ wgp: XMLElement, package: Package? = nil, text: TextReader? = nil) -> ShapeGroup? {
        guard let transform = wgp.firstChild(named: "grpSpPr")?.firstChild(named: "xfrm") else { return nil }
        let (_, _, width, height) = frame(transform)
        guard width > 0, height > 0 else { return nil }
        // The group's own frame from its corner; its children's units into it.
        var mapping = GroupMapping().child(transform)
        let (x, y, _, _) = frame(transform)
        mapping.offsetX -= x
        mapping.offsetY -= y
        let shapes = members(wgp, mapping: mapping, centerX: width / 25_400, centerY: height / 25_400,
                             package: package, text: text)
        return shapes.isEmpty ? nil : ShapeGroup(width: width / 12_700, height: height / 12_700, shapes: shapes)
    }

    private static func members(_ root: XMLElement, mapping: GroupMapping, centerX: Double, centerY: Double,
                                package: Package? = nil, text: TextReader? = nil) -> [ShapeSpec] {
        var shapes: [ShapeSpec] = []
        func collect(_ group: XMLElement, _ mapping: GroupMapping, centerX: Double, centerY: Double) {
            let start = shapes.count
            for child in group.children {
                switch child.name {
                case "wsp", "pic", "graphicFrame", "sp", "cxnSp":
                    var shape = ["sp", "cxnSp"].contains(child.name) ? diagramShape(child) : shape(child, text: text)
                    if child.name == "pic" {
                        guard let id = child.firstDescendant(atPath: "blipFill/blip")?.attribute("embed"),
                              let bytes = package?.part(data: id) else { continue }
                        shape.media = .picture(id, bytes)
                        shape.text = child.firstDescendant(atPath: "nvPicPr/cNvPr")?.attribute("descr") ?? ""
                    } else if child.name == "graphicFrame" {
                        guard let id = descendant("chart", in: child)?.attribute("id"),
                              let spec = package?.chart(id) else { continue }
                        shape.media = .chart(spec)
                        shape.text = spec.title ?? ""
                    }
                    guard let transform = child.firstDescendant(atPath: "spPr/xfrm") ?? child.firstChild(named: "xfrm") else { continue }
                    let (x, y, width, height) = frame(transform)
                    let placed = mapping.frame(x: x, y: y, width: width, height: height)
                    shape.frame = ShapeFrame(
                        x: placed.x / 12_700, y: placed.y / 12_700, width: placed.width / 12_700, height: placed.height / 12_700
                    )
                    shapes.append(shape)
                case "grpSp":
                    let nested = child.firstChild(named: "grpSpPr")?.firstChild(named: "xfrm")
                    let (x, y, w, h) = nested.map(frame) ?? (0, 0, 0, 0)
                    let rect = mapping.frame(x: x, y: y, width: w, height: h)
                    collect(child, mapping.child(nested), centerX: (rect.x + rect.width / 2) / 12_700,
                            centerY: (rect.y + rect.height / 2) / 12_700)
                default:
                    continue
                }
            }
            guard let transform = group.firstDescendant(atPath: "grpSpPr/xfrm"), isTurned(transform) else { return }
            let angle = Double(transform.attribute("rot").flatMap(Int32.init) ?? 0) / 60_000
            let radians = angle * .pi / 180
            let flipX = ["1", "true"].contains(transform.attribute("flipH") ?? "")
            let flipY = ["1", "true"].contains(transform.attribute("flipV") ?? "")
            for index in start..<shapes.count {
                guard var rect = shapes[index].frame else { continue }
                let dx = (rect.x + rect.width / 2 - centerX) * (flipX ? -1 : 1)
                let dy = (rect.y + rect.height / 2 - centerY) * (flipY ? -1 : 1)
                rect.x = centerX + dx * cos(radians) - dy * sin(radians) - rect.width / 2
                rect.y = centerY + dx * sin(radians) + dy * cos(radians) - rect.height / 2
                shapes[index].frame = rect
                if flipX != flipY { shapes[index].rotation.negate() }
                shapes[index].rotation += angle
                if flipX { shapes[index].flipsHorizontally.toggle() }
                if flipY { shapes[index].flipsVertically.toggle() }
            }
        }
        collect(root, mapping, centerX: centerX, centerY: centerY)
        return shapes
    }

    private static func diagramShapes(_ drawing: XMLElement) -> [XMLElement] {
        drawing.children.flatMap { child -> [XMLElement] in
            if child.name == "sp" || child.name == "cxnSp" { return [child] }
            return diagramShapes(child)
        }
    }

    private static func diagramShape(_ sp: XMLElement) -> ShapeSpec {
        var shape = ShapeSpec()
        let properties = sp.firstChild(named: "spPr")
        read(properties: properties, style: sp.firstChild(named: "style"), into: &shape)
        if let body = sp.firstChild(named: "txBody") {
            if let properties = body.firstChild(named: "bodyPr") { readBody(properties, into: &shape) }
            let paragraphs = diagramParagraphs(body)
            shape.paragraphs = paragraphs
            shape.text = paragraphs.map(\.text).joined(separator: "\n")
            if let size = paragraphs.first?.runs.first?.style.fontSize { shape.fontSize = Double(size) / 2 }
        }
        shape.textColorHex = shape.textColorHex ?? (shape.fillHex == nil ? "000000" : "FFFFFF")
        shape.originalText = shape.text
        shape.originalFillHex = shape.fillHex
        shape.originalLineHex = shape.lineHex
        return shape
    }

    private static func diagramParagraphs(_ body: XMLElement) -> [ShapeParagraph] {
        func styled(_ properties: XMLElement?, over base: RunStyle) -> RunStyle {
            guard let properties else { return base }
            var style = base
            if let value = properties.attribute("sz").flatMap(UInt32.init), (100...400000).contains(value) {
                style.fontSize = Int((Double(value) / 50).rounded())
            }
            if let name = properties.firstChild(named: "latin")?.attribute("typeface"), !name.hasPrefix("+") {
                style.fontName = name
            }
            if let ink = color(in: properties.firstChild(named: "solidFill")) { style.colorHex = ink }
            if let bold = properties.attribute("b") { style.isBold = ["1", "true", "on"].contains(bold) }
            if let italic = properties.attribute("i") { style.isItalic = ["1", "true", "on"].contains(italic) }
            if let underline = properties.attribute("u") { style.underline = underline != "none" }
            if let strike = properties.attribute("strike") { style.isStruckThrough = strike != "noStrike" }
            if let caps = properties.attribute("cap") { style.allCaps = caps == "all" }
            return style
        }
        let list = body.firstChild(named: "lstStyle")
        return body.children(named: "p").map { paragraph in
            let direct = paragraph.firstChild(named: "pPr")
            let level = min(8, direct?.attribute("lvl").flatMap(UInt8.init) ?? 0)
            let sources = [list?.firstChild(named: "defPPr"), list?.firstChild(named: "lvl\(level + 1)pPr"), direct].compactMap { $0 }
            var defaults = RunStyle()
            defaults.fontSize = 22
            var result = ShapeParagraph(runs: [])
            for source in sources {
                defaults = styled(source.firstChild(named: "defRPr"), over: defaults)
                switch source.attribute("algn") {
                case "l": result.alignment = .leading
                case "r": result.alignment = .trailing
                case "ctr": result.alignment = .center
                case "just", "justLow", "dist", "thaiDist": result.alignment = .justified
                default: break
                }
                if let pct = source.firstDescendant(atPath: "lnSpc/spcPct")?.attribute("val").flatMap(UInt32.init) {
                    result.lineHeightMultiple = min(10, max(0.1, Double(pct) / 100_000))
                }
            }
            func space(_ name: String) -> Double {
                guard let item = sources.reversed().compactMap({ $0.firstChild(named: name) }).first else { return 0 }
                if let points = item.firstChild(named: "spcPts")?.attribute("val").flatMap(UInt32.init) {
                    return Double(points) / 100
                }
                let percent = item.firstChild(named: "spcPct")?.attribute("val").flatMap(UInt32.init) ?? 0
                return Double(percent) / 100_000 * Double(defaults.fontSize ?? 22) / 2
            }
            result.spaceBefore = space("spcBef")
            result.spaceAfter = space("spcAft")
            for child in paragraph.children {
                let value: String
                switch child.name {
                case "br": value = "\n"
                case "r", "fld": value = child.firstChild(named: "t")?.text ?? ""
                default: continue
                }
                let style = styled(child.firstChild(named: "rPr"), over: defaults)
                result.runs.append(ShapeRun(text: value, style: style))
            }
            return result
        }
    }

    static func customOutline(_ properties: XMLElement) -> ShapeOutline? {
        let extent = properties.firstDescendant(atPath: "xfrm/ext")
        guard let geometry = properties.firstChild(named: "custGeom"),
              let paths = geometry.firstChild(named: "pathLst")?.children(named: "path"), paths.count == 1,
              let path = paths.first, let width = (path.attribute("w") ?? extent?.attribute("cx")).flatMap(Double.init),
              let height = (path.attribute("h") ?? extent?.attribute("cy")).flatMap(Double.init),
              width >= 1, height >= 1, width.isFinite, height.isFinite else { return nil }
        let guides = DrawingGuides(geometry, width: width, height: height)
        var current: ShapePoint?
        var start: ShapePoint?
        var elements: [ShapeOutline.Element] = []
        for command in path.children {
            var points: [ShapePoint] = []
            for point in command.children(named: "pt") {
                guard let x = guides.value(point.attribute("x")), let y = guides.value(point.attribute("y")),
                      abs(x / width) <= 1000, abs(y / height) <= 1000 else { return nil }
                points.append(ShapePoint(x: x / width, y: y / height))
            }
            switch (command.name, points.count) {
            case ("moveTo", 1):
                start = points[0]
                elements.append(.move(points[0]))
            case ("lnTo", 1): elements.append(.line(points[0]))
            case ("quadBezTo", 2): elements.append(.quadCurve(points[1], control: points[0]))
            case ("cubicBezTo", 3): elements.append(.curve(points[2], control1: points[0], control2: points[1]))
            case ("arcTo", 0):
                guard let origin = current, let curves = guides.arc(command, from: origin, width: width, height: height) else { return nil }
                elements += curves
                if case .curve(let end, _, _) = curves.last { current = end }
            case ("close", 0):
                current = start
                elements.append(.close)
            default: return nil
            }
            if let end = points.last { current = end }
        }
        guard case .move = elements.first, elements.count > 1 else { return nil }
        return ShapeOutline(width: 1, height: 1, elements: elements)
    }

    /// Fill and line, from the shape's own properties, else its style's theme references.
    private static func routeConnector(_ geometry: XMLElement, into shape: inout ShapeSpec) {
        let curved = shape.geometry.hasPrefix("curvedConnector")
        let prefix = curved ? "curvedConnector" : "bentConnector"
        guard shape.geometry.hasPrefix(prefix), let count = Int(shape.geometry.dropFirst(prefix.count)),
              (2...5).contains(count) else { return }
        var adjustments = [0.5, 0.5, 0.5]
        for guide in geometry.firstChild(named: "avLst")?.children(named: "gd") ?? [] {
            guard let name = guide.attribute("name"), name.hasPrefix("adj"),
                  let index = Int(name.dropFirst(3)), (1...3).contains(index),
                  let formula = guide.attribute("fmla"), formula.hasPrefix("val "),
                  let value = Double(formula.dropFirst(4)), value.isFinite else { continue }
            adjustments[index - 1] = min(100, max(-100, value / 100_000))
        }
        let x = count == 2 ? 1 : adjustments[0]
        let y = count <= 3 ? 1 : adjustments[1]
        var points = [ShapePoint(x: 0, y: 0), ShapePoint(x: x, y: 0), ShapePoint(x: x, y: y)]
        if count == 5 {
            points.append(.init(x: adjustments[2], y: y))
            points.append(.init(x: adjustments[2], y: 1))
        } else if count == 4 {
            points.append(.init(x: 1, y: y))
        }
        if count > 2 { points.append(.init(x: 1, y: 1)) }
        points = points.reduce(into: [ShapePoint]()) { if $0.last != $1 { $0.append($1) } }
        func direction(_ a: ShapePoint, _ b: ShapePoint) -> ShapePoint {
            let length = hypot(b.x - a.x, b.y - a.y)
            return ShapePoint(x: (b.x - a.x) / length, y: (b.y - a.y) / length)
        }
        let last = points.count - 1
        shape.connectorDirections = [direction(points[0], points[1]), direction(points[last - 1], points[last])]
        var elements: [ShapeOutline.Element] = [.move(points[0])]
        if curved && last > 1 {
            for i in 1..<last {
                let corner = points[i], next = points[i + 1]
                let end = i + 1 == last ? next : ShapePoint(x: (corner.x + next.x) / 2, y: (corner.y + next.y) / 2)
                elements.append(.quadCurve(end, control: corner))
            }
        } else {
            elements += points.dropFirst().map(ShapeOutline.Element.line)
        }
        shape.outline = ShapeOutline(width: 1, height: 1, elements: elements)
        shape.fillHex = nil
        shape.gradient = nil
        shape.pattern = nil
    }

    static func read(properties: XMLElement?, style: XMLElement?, into shape: inout ShapeSpec) {
        shape.outline = properties.flatMap(customOutline)
        shape.geometry = properties?.firstChild(named: "prstGeom")?.attribute("prst") ?? "rect"
        if let transform = properties?.firstChild(named: "xfrm") {
            shape.rotation = (Double(transform.attribute("rot") ?? "") ?? 0) / 60_000
            shape.flipsHorizontally = ["1", "true"].contains(transform.attribute("flipH") ?? "")
            shape.flipsVertically = ["1", "true"].contains(transform.attribute("flipV") ?? "")
        }
        if properties?.firstChild(named: "noFill") != nil {
            shape.fillHex = nil
        } else if let fill = properties?.firstChild(named: "solidFill") {
            shape.fillHex = color(in: fill)
            shape.fillAlpha = alpha(in: fill)
        } else if let fill = properties?.firstChild(named: "gradFill"), let read = gradient(fill) {
            shape.gradient = read
            shape.fillHex = read.stops.first?.colorHex
        } else if let fill = properties?.firstChild(named: "pattFill") {
            // Word's own colours, black on white, where it gives none.
            let foreground = color(in: fill.firstChild(named: "fgClr")) ?? "000000"
            let background = color(in: fill.firstChild(named: "bgClr")) ?? "FFFFFF"
            shape.pattern = ShapePattern(
                preset: fill.attribute("prst") ?? "pct5", foregroundHex: foreground, backgroundHex: background
            )
            shape.fillHex = background
        } else if let reference = style?.firstChild(named: "fillRef") {
            shape.fillHex = color(in: reference)
        }
        if let line = properties?.firstChild(named: "ln") {
            if let width = line.attribute("w").flatMap(Double.init) { shape.lineWidth = width / 12_700 }
            shape.lineDashes = dashes(of: line)
            shape.hasRoundCaps = line.attribute("cap") == "rnd"
            shape.lineStart = line.firstChild(named: "headEnd").flatMap(lineEnd)
            shape.lineEnd = line.firstChild(named: "tailEnd").flatMap(lineEnd)
            if line.firstChild(named: "noFill") != nil {
                shape.lineHex = nil
            } else if let fill = line.firstChild(named: "solidFill") {
                shape.lineHex = color(in: fill)
                shape.lineAlpha = alpha(in: fill)
            } else if let reference = style?.firstChild(named: "lnRef") {
                shape.lineHex = color(in: reference)
            }
        } else if let reference = style?.firstChild(named: "lnRef") {
            shape.lineHex = color(in: reference)
        }
        if let preset = properties?.firstChild(named: "prstGeom") { routeConnector(preset, into: &shape) }
        if let font = style?.firstChild(named: "fontRef") { shape.textColorHex = color(in: font) }
        if let effects = properties?.firstChild(named: "effectLst") {
            if let shadow = effects.firstChild(named: "outerShdw") {
                func points(_ name: String) -> Double { (Double(shadow.attribute(name) ?? "") ?? 0) / 12_700 }
                shape.shadow = ShapeShadow(
                    blur: points("blurRad"), distance: points("dist"),
                    direction: (Double(shadow.attribute("dir") ?? "") ?? 0) / 60_000,
                    colorHex: color(in: shadow) ?? "000000", alpha: alpha(in: shadow),
                    turnsWithShape: ["1", "true"].contains(shadow.attribute("rotWithShape") ?? "")
                )
            }
            if let glow = effects.firstChild(named: "glow"), let hex = color(in: glow) {
                let radius = (Double(glow.attribute("rad") ?? "") ?? 0) / 12_700
                if radius > 0 { shape.glow = ShapeGlow(radius: radius, colorHex: hex, alpha: alpha(in: glow)) }
            }
        }
    }

    /// The effects Libretto draws as Word does, and an outer shadow's attributes that keep it so:
    /// one not stretched or skewed.
    static func isDrawn(effect: XMLElement) -> Bool {
        switch effect.name {
        case "outerShdw":
            let unstretched = ["sx", "sy"].allSatisfy { (effect.attribute($0) ?? "100000") == "100000" }
            let unskewed = ["kx", "ky"].allSatisfy { (effect.attribute($0) ?? "0") == "0" }
            return unstretched && unskewed
        case "glow":
            return true
        default:
            return false
        }
    }

    /// An `a:headEnd` or `a:tailEnd`, unless it is none.
    static func lineEnd(_ element: XMLElement) -> ShapeLineEnd? {
        guard let kind = element.attribute("type").flatMap(ShapeLineEnd.Kind.init(rawValue:)) else { return nil }
        func size(_ name: String) -> Double { ["sm": 2, "lg": 5][element.attribute(name) ?? ""] ?? 3 }
        return ShapeLineEnd(kind: kind, width: size("w"), length: size("len"))
    }

    /// Word's preset dashes, each dash and gap in widths of the line.
    public static let presetDashes: [String: [Double]] = [
        "dot": [1, 3], "dash": [4, 3], "dashDot": [4, 3, 1, 3], "lgDash": [8, 3], "lgDashDot": [8, 3, 1, 3],
        "lgDashDotDot": [8, 3, 1, 3, 1, 3], "sysDot": [1, 1], "sysDash": [3, 1], "sysDashDot": [3, 1, 1, 1],
        "sysDashDotDot": [3, 1, 1, 1, 1, 1],
    ]

    /// A line's dashes and gaps, in widths of the line: a preset's, or its own (`a:ds`, in thousandths
    /// of a percent); `nil` for a solid line.
    static func dashes(of line: XMLElement) -> [Double]? {
        if let custom = line.firstChild(named: "custDash") {
            let pattern = custom.children(named: "ds").flatMap { stop in
                ["d", "sp"].map { (Double(stop.attribute($0) ?? "") ?? 0) / 100_000 }
            }
            return pattern.contains(where: { $0 > 0 }) ? pattern.map { max($0, 0.01) } : nil
        }
        return line.firstChild(named: "prstDash")?.attribute("val").flatMap { presetDashes[$0] }
    }

    /// An `a:gradFill`'s stops, in order, and which way it runs.
    static func gradient(_ fill: XMLElement, resolve: (XMLElement) -> String? = { color(in: $0) }) -> ShapeGradient? {
        let stops = fill.firstChild(named: "gsLst")?.children(named: "gs").compactMap { stop -> ShapeGradient.Stop? in
            guard let hex = resolve(stop) else { return nil }
            let position = (Double(stop.attribute("pos") ?? "") ?? 0) / 100_000
            return ShapeGradient.Stop(position: min(1, max(0, position)), colorHex: hex, alpha: alpha(in: stop))
        }.sorted { $0.position < $1.position } ?? []
        guard !stops.isEmpty else { return nil }
        let kind: ShapeGradient.Kind
        if let path = fill.firstChild(named: "path") {
            let rect = path.firstChild(named: "fillToRect")
            func fraction(_ name: String) -> Double { (Double(rect?.attribute(name) ?? "") ?? 0) / 100_000 }
            kind = .path(
                focus: ShapeInsets(left: fraction("l"), top: fraction("t"), right: fraction("r"), bottom: fraction("b")),
                isCircle: path.attribute("path") == "circle"
            )
        } else {
            let line = fill.firstChild(named: "lin")
            kind = .linear(
                angle: (Double(line?.attribute("ang") ?? "") ?? 0) / 60_000,
                scaled: ["1", "true"].contains(line?.attribute("scaled") ?? "")
            )
        }
        let turns = !["0", "false"].contains(fill.attribute("rotWithShape") ?? "1")
        return ShapeGradient(stops: stops, kind: kind, turnsWithShape: turns)
    }

    /// How solid the colour an element holds is: its `a:alpha`, from 0 to 1.
    public static func alpha(in element: XMLElement?) -> Double {
        guard let element else { return 1 }
        for child in element.children where ["srgbClr", "schemeClr", "sysClr", "prstClr", "scrgbClr", "hslClr"].contains(child.name) {
            guard let value = child.firstChild(named: "alpha")?.attribute("val").flatMap(Double.init) else { return 1 }
            return min(1, max(0, value / 100_000))
        }
        return 1
    }

    /// The Office theme's colours, which shapes refer to by role.
    public static let themeColors: [String: String] = [
        "accent1": "4472C4", "accent2": "ED7D31", "accent3": "A5A5A5", "accent4": "FFC000", "accent5": "5B9BD5",
        "accent6": "70AD47", "dk1": "000000", "lt1": "FFFFFF", "dk2": "44546A", "lt2": "E7E6E6", "tx1": "000000",
        "bg1": "FFFFFF", "tx2": "44546A", "bg2": "E7E6E6", "hlink": "0563C1", "folHlink": "954F72",
    ]

    /// The colour a fill or reference holds: an RGB value, a theme colour, or a system colour, with any shading applied.
    public static func color(in element: XMLElement?) -> String? {
        guard let element else { return nil }
        return element.children.lazy.compactMap { color(for: $0) }.first
    }

    static func color(for child: XMLElement) -> String? {
        var base: String?
        switch child.name {
        case "srgbClr": base = child.attribute("val")
        case "schemeClr": base = child.attribute("val").flatMap { themeColors[$0] }
        case "sysClr": base = child.attribute("lastClr")
        case "prstClr": base = ["black": "000000", "white": "FFFFFF", "red": "FF0000", "blue": "0000FF", "green": "00FF00"][child.attribute("val") ?? ""]
        default: return nil
        }
        guard let hex = base?.uppercased() else { return nil }
        return adjusted(hex, by: child)
    }

    /// `a:lumMod` and `a:lumOff`, `a:tint` and `a:shade`, as near as RGB comes.
    static func adjusted(_ hex: String, by element: XMLElement) -> String {
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return hex }
        var red = Double((value >> 16) & 0xFF) / 255
        var green = Double((value >> 8) & 0xFF) / 255
        var blue = Double(value & 0xFF) / 255
        func percent(_ name: String) -> Double? {
            element.firstChild(named: name)?.attribute("val").flatMap(Double.init).map { $0 / 100_000 }
        }
        let modulation = percent("lumMod") ?? 1
        let offset = percent("lumOff") ?? 0
        red = red * modulation + offset
        green = green * modulation + offset
        blue = blue * modulation + offset
        if let tint = percent("tint") {
            red += (1 - red) * (1 - tint)
            green += (1 - green) * (1 - tint)
            blue += (1 - blue) * (1 - tint)
        }
        if let shade = percent("shade") {
            red *= shade
            green *= shade
            blue *= shade
        }
        func byte(_ component: Double) -> Int { Int((min(1, max(0, component)) * 255).rounded()) }
        return String(format: "%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    // MARK: - Charts

    /// The chart groups Libretto draws, and what each is drawn as.
    private static let chartKinds: [(String, ChartSpec.Kind)] = [
        ("barChart", .column), ("bar3DChart", .column), ("lineChart", .line), ("line3DChart", .line),
        ("areaChart", .area), ("area3DChart", .area), ("pieChart", .pie), ("pie3DChart", .pie),
        ("doughnutChart", .doughnut), ("scatterChart", .scatter), ("radarChart", .radar),
        ("bubbleChart", .bubble), ("stockChart", .stock), ("surfaceChart", .surface), ("surface3DChart", .surface), ("ofPieChart", .pie),
    ]

    /// The groups drawn only roughly: in 3-D, or as the nearest kind Libretto draws.
    private static let roughChartGroups: Set<String> = [
        "bar3DChart", "line3DChart", "area3DChart", "pie3DChart", "bubbleChart", "stockChart", "ofPieChart",
        "surfaceChart", "surface3DChart",
    ]

    public static func chart(_ root: XMLElement, package: Package? = nil) -> ChartSpec? {
        guard let plot = descendant("plotArea", in: root) else { return nil }
        let groups = plot.children.compactMap { element in
            chartKinds.first { $0.0 == element.name }.map { entry in
                let invalidStock = entry.1 == .stock && !(3...4).contains(element.children(named: "ser").count)
                return (element, invalidStock ? .line : entry.1)
            }
        }
        guard let (element, kind) = groups.first else { return nil }
        var chart = ChartSpec(kind: kind)
        if kind == .doughnut, let raw = element.firstChild(named: "holeSize")?.attribute("val"),
           let percent = Int(raw.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), (10...90).contains(percent) {
            chart.holeSize = percent
        }
        if kind == .column, element.firstChild(named: "barDir")?.attribute("val") == "bar" { chart.kind = .bar }
        let grouping = element.firstChild(named: "grouping")?.attribute("val") ?? ""
        chart.isStacked = grouping == "stacked" || grouping == "percentStacked"
        func titleText(_ title: XMLElement) -> String? {
            guard let tx = title.firstChild(named: "tx") else { return nil }
            let paragraphs = descendants("p", in: tx).map { descendants("t", in: $0).map(\.text).joined() }
            let text = paragraphs.isEmpty ? descendants("v", in: tx).map(\.text).joined() : paragraphs.joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        if let title = plot.parent?.firstChild(named: "title") {
            chart.title = titleText(title)
            readHeading(title, into: &chart)
        }
        for axis in plot.children where ["catAx", "dateAx", "valAx", "serAx"].contains(axis.name) {
            guard let title = axis.firstChild(named: "title"), let text = titleText(title),
                  let edge = axis.firstChild(named: "axPos")?.attribute("val"), ["l", "r", "t", "b"].contains(edge),
                  !chart.axisTitles.contains(where: { $0.edge == edge }) else { continue }
            if let deleted = axis.firstChild(named: "delete"), !["false", "0", "off"].contains(deleted.attribute("val") ?? "1") { continue }
            let body = title.firstDescendant(atPath: "txPr/bodyPr") ?? descendant("bodyPr", in: title)
            let angle = body?.attribute("rot").flatMap(Int32.init).map { Double($0) / 60_000 }
            let rotation = angle ?? (edge == "l" ? -90.0 : edge == "r" ? 90.0 : 0)
            let run = descendant("rPr", in: title) ?? descendant("defRPr", in: title)
            let size = run?.attribute("sz").flatMap(UInt32.init).map { Double($0) / 100 } ?? 9
            let ink = color(in: run?.firstChild(named: "solidFill")) ?? "444444"
            let bold = ["true", "1", "on"].contains(run?.attribute("b") ?? "0")
            chart.axisTitles.append(.init(text: text, edge: edge, color: ink, size: min(36, max(5, size)), rotation: rotation, bold: bold))
        }
        if let legend = descendant("legend", in: root) {
            let position = legend.firstChild(named: "legendPos")?.attribute("val") ?? "r"
            chart.legend = ChartSpec.LegendPosition(rawValue: position) ?? .bottom
            chart.legendStyle = labelStyle(legend)
        } else {
            chart.legend = nil
        }
        // A combined chart: lines or areas over columns. Groups of round or radar kinds don't combine.
        let combinable: Set<ChartSpec.Kind> = [.column, .line, .area, .stock]
        var stockGroups: [(XMLElement, Range<Int>)] = []
        let axes = plot.children(named: "valAx")
        func valueAxis(_ group: XMLElement) -> XMLElement? {
            let ids = group.children(named: "axId").compactMap { $0.attribute("val") }
            return axes.first { axis in
                guard let id = axis.firstChild(named: "axId")?.attribute("val") else { return false }
                return ids.contains(id)
            }
        }
        let primary = valueAxis(element) ?? axes.first
        let categoryAxes = plot.children.filter { $0.name == "catAx" || $0.name == "dateAx" }
        let ids = element.children(named: "axId").compactMap { $0.attribute("val") }
        if let category = categoryAxes.first(where: { axis in
            axis.firstChild(named: "axId")?.attribute("val").map(ids.contains) == true
        }) ?? categoryAxes.first {
            let reversed = category.firstDescendant(atPath: "scaling/orientation")?.attribute("val") == "maxMin"
            chart.reversedCategories = reversed != (chart.kind == .bar)
            if let interval = category.firstChild(named: "tickLblSkip")?.attribute("val").flatMap(Int.init),
               (1...1_048_576).contains(interval) { chart.categoryLabelInterval = interval }
            if category.firstChild(named: "tickLblPos")?.attribute("val") == "none" ||
                category.firstChild(named: "delete").map({ !["0", "false", "off"].contains($0.attribute("val") ?? "1") }) == true {
                chart.categoryLabelInterval = 0
            }
        }
        chart.categoriesOnTicks = groups.allSatisfy { $0.1 == .line || $0.1 == .area } &&
            primary?.firstChild(named: "crossBetween")?.attribute("val") == "midCat"
        let blanks = descendant("dispBlanksAs", in: root)?.attribute("val") ?? "gap"
        var gaps: [Set<Int>] = []
        var sources: [XMLElement] = []
        var labelGroups: [XMLElement?] = []
        var stacks: [(group: Int, percent: Bool)?] = []
        var secondary: XMLElement?
        for (index, (group, groupKind)) in groups.enumerated() {
            if index > 0 && (!combinable.contains(chart.kind) || !combinable.contains(groupKind)) {
                continue
            }
            let axis = valueAxis(group)
            let separate = axis != nil && axis !== primary && chart.kind != .bar
            if separate { secondary = axis }
            if groupKind == .stock {
                let start = chart.series.count
                stockGroups.append((group, start..<(start + group.children(named: "ser").count)))
            }
            let mode = group.firstChild(named: "grouping")?.attribute("val")
            let stacked = mode == "stacked" || mode == "percentStacked"
            if groupKind == .column { chart.isStacked = stacked }
            let members = group.children(named: "ser")
            func ratio(_ key: String, range: ClosedRange<Int>) -> Double? {
                guard let raw = group.firstChild(named: key)?.attribute("val"),
                      let value = Int(raw.trimmingCharacters(in: CharacterSet(charactersIn: "%"))),
                      range.contains(value) else { return nil }
                return Double(value) / 100
            }
            let gap = ratio("gapWidth", range: 0...500)
            let overlap = ratio("overlap", range: -100...100)
            for (order, series) in members.enumerated() {
                let name = series.firstChild(named: "tx").map { descendants("v", in: $0).map(\.text).joined() } ?? ""
                let raw = points(in: series.firstChild(named: "val") ?? series.firstChild(named: "yVal"))
                if groupKind == .surface { gaps.append(Set(raw.indices.filter { Double(raw[$0])?.isFinite != true })) }
                let values = raw.map { Double($0).flatMap { $0.isFinite ? $0 : nil } ?? 0 }
                let properties = series.firstChild(named: "spPr")
                let line = [.line, .radar, .scatter].contains(groupKind) ? properties?.firstChild(named: "ln") : nil
                let ink = line?.firstChild(named: "solidFill") != nil || line?.firstChild(named: "gradFill") != nil ? line : properties
                let seriesGradient = ink?.firstChild(named: "gradFill").flatMap { gradient($0) }
                let seriesColor = seriesGradient?.stops.first?.colorHex ?? color(in: ink?.firstChild(named: "solidFill"))
                var read = ChartSpec.Series(
                    name: name, values: values, colorHex: seriesColor, kind: index > 0 && groupKind != chart.kind ? groupKind : nil
                )
                if groupKind == .column || groupKind == .bar {
                    let steps = Double(members.count - 1)
                    let spacing = group.name == "bar3DChart" && mode == "standard" ? 0 : 1 - (overlap ?? (stacked ? 1 : 0))
                    let extent = 1 + steps * spacing
                    let width = gap.map { 1 / (extent + $0) } ?? (0.7 / extent)
                    read.barWidth = width
                    read.barOffset = (Double(order) - steps / 2) * spacing * width
                }
                if [.line, .radar, .scatter].contains(groupKind) {
                    let scatter = group.firstChild(named: "scatterStyle")?.attribute("val") ?? "marker"
                    let radar = group.firstChild(named: "radarStyle")?.attribute("val")
                    let visible = group.firstChild(named: "marker")?.attribute("val") ?? "1"
                    var base = ChartSpec.PointSymbol()
                    if (groupKind == .radar && radar != "marker") || ["line", "smooth", "none"].contains(scatter) ||
                        ["0", "false", "off"].contains(visible) { base.name = "none" }
                    read.symbol = symbol(series.firstChild(named: "marker"), over: base, package: package)
                    read.hideLine = line?.firstChild(named: "noFill") != nil ||
                        (groupKind == .scatter && ["marker", "none"].contains(scatter))
                }
                if groupKind == .line || groupKind == .scatter {
                    if let setting = series.firstChild(named: "smooth") ?? group.firstChild(named: "smooth") {
                        read.smooth = !["0", "false", "off"].contains(setting.attribute("val") ?? "1")
                    } else {
                        read.smooth = ["smooth", "smoothMarker"].contains(group.firstChild(named: "scatterStyle")?.attribute("val") ?? "")
                    }
                    if groupKind == .line && blanks != "zero" {
                        read.missing = Set(raw.indices.filter { Double(raw[$0])?.isFinite != true })
                    }
                }
                if groupKind == .bubble || groupKind == .scatter {
                    let xs = points(in: series.firstChild(named: "xVal"))
                    let sizes = points(in: series.firstChild(named: "bubbleSize"))
                    let negatives = ["1", "true", "on"].contains(group.firstChild(named: "showNegBubbles")?.attribute("val") ?? "0")
                    for i in raw.indices {
                        let zero = groupKind == .scatter && blanks == "zero" && raw[i].isEmpty
                        guard let y = zero ? 0 : Double(raw[i]), y.isFinite else { continue }
                        var x = Double(i + 1)
                        if !xs.isEmpty {
                            guard xs.indices.contains(i), let value = Double(xs[i]), value.isFinite else { continue }
                            x = value
                        }
                        var size = 1.0
                        if groupKind == .bubble {
                            guard sizes.indices.contains(i), let value = Double(sizes[i]), value.isFinite,
                                  value > 0 || (value < 0 && negatives) else { continue }
                            size = abs(value)
                        }
                        read.markers.append(.init(index: i, x: x, y: y, size: size))
                    }
                }
                read.gradient = seriesGradient
                for point in series.children(named: "dPt") {
                    guard let index = point.firstChild(named: "idx")?.attribute("val").flatMap(Int.init),
                          values.indices.contains(index) else { continue }
                    if let base = read.symbol, let marker = point.firstChild(named: "marker") {
                        read.pointSymbols[index] = symbol(marker, over: base, package: package)
                    }
                    guard let style = point.firstChild(named: "spPr") else { continue }
                    if let fill = style.firstChild(named: "gradFill").flatMap({ gradient($0) }) {
                        read.pointGradients[index] = fill
                        read.pointColorsHex[index] = fill.stops.first?.colorHex
                    } else if let solid = color(in: style.firstChild(named: "solidFill")) {
                        read.pointGradients[index] = nil
                        read.pointColorsHex[index] = solid
                    }
                }
                read.secondary = separate
                labelGroups.append(group.firstChild(named: "dLbls"))
                sources.append(series)
                stacks.append(stacked ? (index, mode == "percentStacked") : nil)
                chart.series.append(read)
                if chart.categories.isEmpty {
                    chart.categories = points(in: series.firstChild(named: "cat") ?? series.firstChild(named: "xVal"))
                }
            }
        }
        if kind == .pie || kind == .doughnut {
            projectPie(&chart, group: element, view: descendant("view3D", in: root))
        }
        let projected = groups.count == 1 && ["bar3DChart", "area3DChart", "line3DChart"].contains(element.name)
        let hasLabels = labelGroups.contains { $0 != nil } || sources.contains { $0.firstChild(named: "dLbls") != nil }
        if kind == .surface {
            chart.surface = ChartSurface(chart: chart, group: element, axis: primary, view: descendant("view3D", in: root), missing: gaps)
            guard chart.surface != nil else { return nil }
        } else if kind == .scatter || kind == .bubble {
            normalizeMarkers(&chart, group: element, plot: plot, span: blanks == "span")
        } else if combinable.contains(chart.kind) || chart.kind == .bar {
            if projected || chart.series.contains(where: { $0.smooth || !$0.missing.isEmpty }) || hasLabels || !stockGroups.isEmpty || stacks.contains(where: { $0 != nil }) || sources.contains(where: { $0.firstChild(named: "trendline") != nil || $0.firstChild(named: "errBars") != nil }) ||
                secondary != nil || primary?.firstChild(named: "scaling") != nil || primary?.firstChild(named: "majorUnit") != nil ||
                primary?.firstChild(named: "numFmt")?.attribute("formatCode")?.contains(where: { $0 == "0" || $0 == "#" }) == true ||
                chart.series.contains(where: { $0.values.contains(where: { $0 < 0 }) }) {
                scaleCategories(&chart, sources: sources, stacks: stacks, primary: primary, secondary: secondary)
                let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
                for i in chart.series.indices {
                    let series = chart.series[i]
                    guard !series.hideLine, series.smooth || !series.missing.isEmpty else { continue }
                    let points: [ChartSpec.Marker] = series.spans.indices.compactMap { j in
                        guard !series.missing.contains(j) else { return nil }
                        return .init(index: j, x: chart.categoryPosition(j, count: count), y: series.spans[j][1], size: 0)
                    }
                    chart.series[i].linePath = linePath(points, smooth: series.smooth, span: blanks == "span")
                }
            }
        }
        for (group, range) in stockGroups {
            chart.candles += candles(group, series: chart.series[range], sources: sources[range])
        }
        if hasLabels { chart.dataLabels = chartLabels(chart, sources: sources, groups: labelGroups) }
        if projected {
            chart.surface = ChartSurface(projecting: chart, group: element, view: descendant("view3D", in: root), span: blanks == "span")
        }
        return chart.series.isEmpty ? nil : chart
    }

    private static func candles(_ group: XMLElement, series: ArraySlice<ChartSpec.Series>,
                                sources: ArraySlice<XMLElement>) -> [ChartSpec.Candle] {
        let bars = group.firstChild(named: "upDownBars")
        let gap = bars?.firstChild(named: "gapWidth")?.attribute("val").flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "%"))) } ?? 150
        let width = 100 / (100 + Double(max(0, min(500, gap))))
        func fill(_ name: String) -> String? {
            color(in: bars?.firstChild(named: name)?.firstDescendant(atPath: "spPr/solidFill"))
        }
        let up = fill("upBars") ?? "FFFFFF", down = fill("downBars") ?? "333333"
        let raw = sources.map { points(in: $0.firstChild(named: "val")) }
        let high = series.endIndex - 3, low = high + 1, close = low + 1
        let count = raw.map(\.count).min() ?? 0
        return (0..<count).compactMap { i in
            guard raw.allSatisfy({ Double($0[i])?.isFinite == true }),
                  series.allSatisfy({ $0.spans.indices.contains(i) }) else { return nil }
            let open = series.count == 4 ? series.startIndex : nil
            let rising = open.map { series[close].values[i] >= series[$0].values[i] } ?? true
            return ChartSpec.Candle(index: i, high: series[high].spans[i][1], low: series[low].spans[i][1],
                                    close: series[close].spans[i][1], open: open.map { series[$0].spans[i][1] },
                                    width: width, fill: rising ? up : down)
        }
    }

    private static func scaleCategories(_ chart: inout ChartSpec, sources: [XMLElement], stacks: [(group: Int, percent: Bool)?],
                                        primary: XMLElement?, secondary: XMLElement?) {
        let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
        guard count > 0 else { return }
        for side in [false, true] {
            let indices = chart.series.indices.filter { chart.series[$0].secondary == side }
            guard !indices.isEmpty else { continue }
            let percent = indices.allSatisfy { stacks[$0]?.percent == true }
            if side { chart.secondaryPercentAxis = percent } else { chart.percentAxis = percent }
            var limits: [Double] = []
            var positive: [Int: Double] = [:], negative: [Int: Double] = [:]
            var totals: [Int: Double] = [:], scales: [Int: Double] = [:]
            var current: Int?
            for i in indices {
                let stack = stacks[i]
                if let stack, current != stack.group {
                    current = stack.group
                    positive.removeAll(keepingCapacity: true)
                    negative.removeAll(keepingCapacity: true)
                    if stack.percent {
                        totals.removeAll(keepingCapacity: true)
                        scales.removeAll(keepingCapacity: true)
                        for j in i..<stacks.count {
                            guard stacks[j]?.group == stack.group else { break }
                            for (index, value) in chart.series[j].values.enumerated() where value != 0 {
                                let scale = max(scales[index] ?? 0, abs(value))
                                totals[index] = (totals[index] ?? 0) * ((scales[index] ?? 0) / scale) + abs(value) / scale
                                scales[index] = scale
                                limits.append(value < 0 ? -1 : 1)
                            }
                        }
                    }
                }
                chart.series[i].spans = chart.series[i].values.enumerated().map { index, raw in
                    let value = stack?.percent == true ? raw / (scales[index] ?? 1) / (totals[index] ?? 1) : raw
                    let previous = value < 0 ? negative[index] : positive[index]
                    let base = stack == nil ? 0 : previous ?? 0
                    let sum = base + value
                    let end = sum.isFinite ? sum : value
                    if stack != nil {
                        if value < 0 { negative[index] = end } else { positive[index] = end }
                    }
                    limits.append(end)
                    return [base, end]
                }
            }
            var annotations: [Int: [ChartSpec.Marker]] = [:]
            for i in indices {
                let source = sources[i]
                guard source.firstChild(named: "trendline") != nil || source.firstChild(named: "errBars") != nil else { continue }
                let raw = points(in: source.firstChild(named: "val") ?? source.firstChild(named: "yVal"))
                let markers: [ChartSpec.Marker] = raw.indices.compactMap { j in
                    guard let value = Double(raw[j]), value.isFinite else { return nil }
                    return .init(index: j, x: Double(j + 1), y: chart.series[i].spans[j][1], size: 1)
                }
                annotations[i] = markers
                for bar in errorBars(source, points: markers, categories: true) {
                    limits.append(bar.low)
                    limits.append(bar.high)
                }
            }
            let axis = MarkerAxis(side ? secondary : primary, values: limits)
            for (i, markers) in annotations {
                let category = MarkerAxis(categories: count, offset: chart.series[i].barOffset,
                                          onTicks: chart.categoriesOnTicks, reversed: chart.reversedCategories)
                chart.series[i].segments = segments(sources[i], points: markers, x: category, y: axis, categories: true)
            }
            if side {
                chart.secondaryTicks = axis.ticks
                chart.secondaryTickPositions = chart.secondaryTicks.compactMap(axis.position)
                chart.secondaryTickLabels = tickLabels(chart.secondaryTicks, axis: secondary)
            } else {
                chart.yTicks = axis.ticks
                chart.yTickPositions = chart.yTicks.compactMap(axis.position)
                chart.yTickLabels = tickLabels(chart.yTicks, axis: primary)
            }
            for i in indices {
                chart.series[i].spans = chart.series[i].spans.map { pair in
                    pair.map { axis.position(min(axis.high, max(axis.low, $0))) ?? 0 }
                }
            }
        }
    }

    private struct MarkerAxis {
        let low, high: Double
        let logarithmic, reversed: Bool
        let base, unit: Double?

        init(categories: Int, offset: Double, onTicks: Bool, reversed: Bool) {
            low = onTicks && categories > 1 ? 1 : 0.5 - offset
            high = onTicks && categories > 1 ? Double(categories) : Double(categories) + low
            logarithmic = false
            self.reversed = reversed
            base = nil
            unit = nil
        }

        init(_ axis: XMLElement?, values: [Double]) {
            let scaling = axis?.firstChild(named: "scaling")
            func value(_ key: String) -> Double? {
                guard let number = scaling?.firstChild(named: key)?.attribute("val").flatMap(Double.init),
                      number.isFinite else { return nil }
                return number
            }
            reversed = scaling?.firstChild(named: "orientation")?.attribute("val") == "maxMin"
            base = value("logBase").flatMap { (2...1000).contains($0) ? $0 : nil }
            let logScale = base != nil
            logarithmic = logScale
            let requested = axis?.firstChild(named: "majorUnit")?.attribute("val").flatMap(Double.init)
            unit = requested.flatMap { !logScale && $0 > 0 && $0.isFinite ? $0 : nil }
            let valid = logScale ? values.filter { $0 > 0 } : values
            let floor = logScale ? valid.min() ?? 1 : min(0, valid.min() ?? 0)
            let ceiling = logScale ? valid.max() ?? 10 : max(0, valid.max() ?? 0)
            func rounded(_ bound: Double, by step: Double?, _ direction: FloatingPointRoundingRule) -> Double {
                guard let step else { return bound }
                let quotient = bound / step
                let nearest = quotient.rounded()
                let result = (abs(quotient - nearest) < 1e-10 ? nearest : quotient.rounded(direction)) * step
                return result.isFinite ? result : bound
            }
            let start = value("min").flatMap { !logScale || $0 > 0 ? $0 : nil } ?? rounded(floor, by: unit, .down)
            let end = value("max").flatMap { !logScale || $0 > 0 ? $0 : nil } ?? rounded(ceiling, by: unit, .up)
            if start < end {
                low = start
                high = end
            } else if floor < ceiling {
                low = floor
                high = ceiling
            } else {
                low = logScale ? min(1, floor) : 0
                high = logScale ? max(10, floor) : 1
            }
        }

        var ticks: [Double] {
            if let base {
                let first = Int(ceil(log(low) / log(base) - 1e-10))
                let last = Int(floor(log(high) / log(base) + 1e-10))
                if first <= last {
                    let stride = max(1, (last - first + 199) / 200)
                    let powers = Swift.stride(from: first, through: last, by: stride).map {
                        min(high, max(low, pow(base, Double($0))))
                    }
                    return reversed ? powers.reversed() : powers
                }
            }
            if let unit {
                let count = (high - low) / unit
                if count.isFinite && count <= 200 {
                    var result = [low]
                    for index in 1...201 {
                        let raw = low.addingProduct(Double(index), unit)
                        let value = abs(raw) < unit * 1e-10 ? 0 : raw
                        guard let previous = result.last, value.isFinite, value > previous else { break }
                        if abs(value - high) <= unit * 1e-10 {
                            result.append(high)
                            break
                        }
                        guard value < high else { break }
                        result.append(value)
                    }
                    if result.count > 1 || count < 1 { return reversed ? result.reversed() : result }
                }
            }
            return (0...4).map { index in
                let t = Double(reversed ? 4 - index : index) / 4
                if t == 0 { return low }
                if t == 1 { return high }
                return logarithmic ? exp(log(low) * (1 - t) + log(high) * t) : low * (1 - t) + high * t
            }
        }

        func position(_ value: Double) -> Double? {
            guard value >= low, value <= high else { return nil }
            if value == low { return reversed ? 1 : 0 }
            if value == high { return reversed ? 0 : 1 }
            let scale = max(abs(low), abs(high))
            let t = logarithmic && log(high) > log(low) ? (log(value) - log(low)) / (log(high) - log(low))
                : (value / scale - low / scale) / (high / scale - low / scale)
            guard t.isFinite else { return nil }
            return reversed ? 1 - t : t
        }
    }

    private struct ErrorBar {
        let horizontal: Bool
        let low, high, position: Double
    }

    private static func errorBars(_ source: XMLElement, points: [ChartSpec.Marker], categories: Bool) -> [ErrorBar] {
        var result: [ErrorBar] = []
        for error in source.children(named: "errBars").prefix(2) {
            let horizontal = !categories && error.firstChild(named: "errDir")?.attribute("val") == "x"
            let direction = error.firstChild(named: "errBarType")?.attribute("val")
            let kind = error.firstChild(named: "errValType")?.attribute("val")
            let value = error.firstChild(named: "val")?.attribute("val").flatMap(Double.init) ?? 1
            guard value.isFinite, value >= 0 else { continue }
            let plus = self.points(in: error.firstChild(named: "plus"))
            let minus = self.points(in: error.firstChild(named: "minus"))
            var amount = value
            if kind == "stdDev" || kind == "stdErr" {
                guard points.count > 1 else { continue }
                let count = Double(points.count)
                let mean = points.reduce(0) { $0 + (horizontal ? $1.x : $1.y) / count }
                var variance = 0.0
                for point in points {
                    let residual = (horizontal ? point.x : point.y) - mean
                    variance += residual * residual / (count - 1)
                }
                amount = kind == "stdErr" ? sqrt(variance / count) : sqrt(variance) * value
            } else if !["fixedVal", "percentage", "cust"].contains(kind ?? "") { continue }
            for point in points {
                let center = horizontal ? point.x : point.y
                func delta(_ custom: [String]) -> Double {
                    if kind == "cust" {
                        guard custom.indices.contains(point.index), let n = Double(custom[point.index]), n.isFinite else { return 0 }
                        return abs(n)
                    }
                    return kind == "percentage" ? abs(center) * amount / 100 : amount
                }
                let low = center - (direction == "plus" ? 0 : delta(minus))
                let high = center + (direction == "minus" ? 0 : delta(plus))
                guard low.isFinite, high.isFinite, low < high else { continue }
                result.append(.init(horizontal: horizontal, low: low, high: high, position: horizontal ? point.y : point.x))
            }
        }
        return result
    }

    private static func segments(_ source: XMLElement, points: [ChartSpec.Marker], x: MarkerAxis, y: MarkerAxis,
                                 categories: Bool = false) -> [[Double]] {
        guard !points.isEmpty else { return [] }
        var result: [[Double]] = []
        func line(_ a: Double, _ b: Double, _ c: Double, _ d: Double) {
            guard a.isFinite, b.isFinite, c.isFinite, d.isFinite else { return }
            var lower = 0.0, upper = 1.0
            func clip(_ start: Double, _ end: Double, _ axis: MarkerAxis) -> Bool {
                if start == end { return start >= axis.low && start <= axis.high }
                let l = (axis.low - start) / (end - start)
                let h = (axis.high - start) / (end - start)
                lower = max(lower, min(l, h))
                upper = min(upper, max(l, h))
                return lower < upper
            }
            guard clip(a, c, x), clip(b, d, y) else { return }
            func position(_ start: Double, _ end: Double, _ axis: MarkerAxis, _ t: Double) -> Double? {
                let value = (1 - t) * start + t * end
                return axis.position(max(axis.low, min(value, axis.high)))
            }
            if let x1 = position(a, c, x, lower), let y1 = position(b, d, y, lower),
               let x2 = position(a, c, x, upper), let y2 = position(b, d, y, upper) {
                result.append([x1, y1, x2, y2])
            }
        }
        for bar in errorBars(source, points: points, categories: categories) {
            if bar.horizontal { line(bar.low, bar.position, bar.high, bar.position) }
            else { line(bar.position, bar.low, bar.position, bar.high) }
        }
        for trend in source.children(named: "trendline").prefix(8) {
            let samples = ChartTrend.samples(trend, points: points, domain: x.low...x.high, curved: x.logarithmic || y.logarithmic)
            for (a, b) in zip(samples, samples.dropFirst()) { line(a.x, a.y, b.x, b.y) }
        }
        return result
    }

    private static func symbol(_ marker: XMLElement?, over base: ChartSpec.PointSymbol, package: Package?) -> ChartSpec.PointSymbol {
        guard let marker else { return base }
        var style = base
        if let name = marker.firstChild(named: "symbol")?.attribute("val") {
            style.name = name
            if name != "picture" { style.picture = nil }
        }
        if style.name == "picture", let fill = marker.firstDescendant(atPath: "spPr/blipFill") {
            style.picture = nil
            if let id = fill.firstChild(named: "blip")?.attribute("embed"), let package,
               package.relationships[id]?.type == OOXML.imageType, let data = package.part(data: id), !data.isEmpty {
                style.picture = .init(chartPath: package.documentPath, id: id, data: data)
            }
        }
        if let size = marker.firstChild(named: "size")?.attribute("val").flatMap(Int.init), (2...72).contains(size) {
            style.size = Double(size)
        }
        if let properties = marker.firstChild(named: "spPr") {
            if let fill = color(in: properties.firstChild(named: "solidFill")) {
                style.fill = fill
                style.hollow = false
            } else if properties.firstChild(named: "noFill") != nil { style.hollow = true }
            if let line = properties.firstChild(named: "ln") {
                style.outline = color(in: line.firstChild(named: "solidFill"))
                let width = line.attribute("w").flatMap(UInt32.init).map { Double($0) / 12_700 } ?? 1
                style.stroke = line.firstChild(named: "noFill") == nil ? min(72, width) : 0
            }
        }
        return style
    }

    private static func linePath(_ points: [ChartSpec.Marker], smooth: Bool, span: Bool) -> [[Double]] {
        var commands: [[Double]] = []
        func connected(_ index: Int) -> Bool {
            index > 0 && index < points.count && (span || points[index].index == points[index - 1].index + 1)
        }
        // Limit tangents at local extrema so curves stay inside their neighbouring values.
        func tangent(_ before: Double, _ after: Double) -> Double {
            guard before * after > 0 else { return 0 }
            return 2 * before * after / (before + after)
        }
        for i in points.indices where connected(i) {
            let a = points[i - 1], b = points[i]
            let first = !connected(i - 1), last = !connected(i + 1)
            if first { commands.append([a.x, a.y]) }
            func controls(_ key: KeyPath<ChartSpec.Marker, Double>) -> (Double, Double) {
                let start = a[keyPath: key], end = b[keyPath: key], delta = end - start
                let left = !smooth || first ? delta : tangent(start - points[i - 2][keyPath: key], delta)
                let right = !smooth || last ? delta : tangent(delta, points[i + 1][keyPath: key] - end)
                return (start + left / 3, end - right / 3)
            }
            let x = controls(\.x), y = controls(\.y)
            commands.append([x.0, y.0, x.1, y.1, b.x, b.y])
        }
        return commands
    }

    private static func normalizeMarkers(_ chart: inout ChartSpec, group: XMLElement, plot: XMLElement, span: Bool) {
        let markers = chart.series.flatMap(\.markers)
        guard let largest = markers.map(\.size).max() else { return }
        let axes = plot.children(named: "valAx")
        let ids = group.children(named: "axId").compactMap { $0.attribute("val") }
        func axis(_ index: Int) -> XMLElement? {
            if ids.indices.contains(index) {
                return axes.first { $0.firstChild(named: "axId")?.attribute("val") == ids[index] }
            }
            let positions = index == 0 ? ["b", "t"] : ["l", "r"]
            return axes.first { positions.contains($0.firstChild(named: "axPos")?.attribute("val") ?? "") }
        }
        let xAxis = MarkerAxis(axis(0), values: markers.map(\.x))
        let yAxis = MarkerAxis(axis(1), values: markers.map(\.y))
        chart.xTicks = xAxis.ticks
        chart.yTicks = yAxis.ticks
        chart.xTickPositions = chart.xTicks.compactMap(xAxis.position)
        chart.yTickPositions = chart.yTicks.compactMap(yAxis.position)
        chart.xTickLabels = tickLabels(chart.xTicks, axis: axis(0))
        chart.yTickLabels = tickLabels(chart.yTicks, axis: axis(1))
        let width = group.firstChild(named: "sizeRepresents")?.attribute("val") == "w"
        let scale = min(300, max(0, Double(group.firstChild(named: "bubbleScale")?.attribute("val") ?? "") ?? 100)) / 100
        let sources = group.children(named: "ser")
        for i in chart.series.indices {
            if sources.indices.contains(i) {
                chart.series[i].segments = segments(sources[i], points: chart.series[i].markers, x: xAxis, y: yAxis)
            }
            chart.series[i].markers = chart.series[i].markers.compactMap { marker in
                guard let x = xAxis.position(marker.x), let y = yAxis.position(marker.y) else { return nil }
                let ratio = marker.size / largest
                return .init(index: marker.index, x: x, y: y, size: chart.kind == .scatter ? 0 : scale * (width ? ratio : ratio.squareRoot()))
            }
            if chart.kind == .scatter && !chart.series[i].hideLine {
                let points = chart.series[i].markers
                if chart.series[i].smooth {
                    chart.series[i].linePath = linePath(points, smooth: true, span: span)
                    continue
                }
                for (a, b) in zip(points, points.dropFirst()) where span || b.index == a.index + 1 {
                    chart.series[i].segments.append([a.x, a.y, b.x, b.y])
                }
            }
        }
    }

    // MARK: - What is drawn more simply

    /// Whether the object a `wp:inline` or `wp:anchor` holds uses anything
    /// Libretto draws more simply than Word does (see `DrawingObject`).
    public static func isDrawnSimplified(_ container: XMLElement, package: Package) -> Bool {
        guard let data = descendant("graphicData", in: container) else { return false }
        switch data.attribute("uri") {
        case shapeURI?:
            return data.firstChild(named: "wsp").map(isSimplified(shape:)) ?? false
        case groupURI?:
            return data.firstChild(named: "wgp").map(isSimplified(group:)) ?? false
        case chartURI?:
            guard let id = data.firstChild(named: "chart")?.attribute("id"), let chart = package.part(id) else { return false }
            return isSimplified(chart: chart)
        case diagramURI?:
            guard let model = data.firstChild(named: "relIds")?.attribute("dm"), let dataPart = package.part(model),
                  let drawing = package.diagramDrawing(for: model, data: dataPart) else { return true }
            let shapes = diagramShapes(drawing)
            return shapes.isEmpty || shapes.contains(where: isSimplified(shape:))
        default:
            return false
        }
    }

    /// A shape's fills, effects, outline and text that Libretto draws more simply.
    static func isSimplified(shape: XMLElement) -> Bool {
        if let properties = shape.firstChild(named: "spPr") {
            if properties.firstChild(named: "custGeom") != nil, customOutline(properties) == nil { return true }
            let effects: Set<String> = ["blipFill", "grpFill", "scene3d", "sp3d"]
            if properties.children.contains(where: { effects.contains($0.name) }) { return true }
            if let pattern = properties.firstChild(named: "pattFill"),
               ShapePattern.isForeground(pattern.attribute("prst") ?? "pct5", x: 0, y: 0) == nil { return true }
            // A gradient out to a rectangle or the shape's own path is drawn as one out to a circle.
            if let path = properties.firstChild(named: "gradFill")?.firstChild(named: "path"),
               path.attribute("path") != "circle" { return true }
            if let list = properties.firstChild(named: "effectLst"), !list.children.allSatisfy(isDrawn(effect:)) { return true }
            if properties.firstChild(named: "effectDag") != nil { return true }
            if let geometry = properties.firstChild(named: "prstGeom")?.attribute("prst"),
               !ShapeSpec.drawnGeometries.contains(geometry) { return true }
            if let line = properties.firstChild(named: "ln") {
                if line.firstChild(named: "gradFill") != nil || line.firstChild(named: "pattFill") != nil { return true }
                if let dash = line.firstChild(named: "prstDash")?.attribute("val"), dash != "solid",
                   presetDashes[dash] == nil { return true }
                for end in ["headEnd", "tailEnd"] {
                    if let type = line.firstChild(named: end)?.attribute("type"), type != "none",
                       ShapeLineEnd.Kind(rawValue: type) == nil { return true }
                }
            }
        }
        // Text set sideways or turned.
        if let body = shape.firstChild(named: "bodyPr") {
            if (Int(body.attribute("rot") ?? "") ?? 0) != 0 { return true }
            if let vertical = body.attribute("vert"), !["horz", "vert", "vert270", "eaVert"].contains(vertical) { return true }
        }
        return false
    }

    /// Prefer a cached preview for groups with effects or mixed media.
    static func isSimplified(group: XMLElement) -> Bool {
        for child in group.children {
            switch child.name {
            case "wsp":
                if isSimplified(shape: child) { return true }
            case "grpSp":
                if isSimplified(group: child) { return true }
            case "grpSpPr", "cNvGrpSpPr", "cNvPr", "nvGrpSpPr":
                if let transform = child.firstChild(named: "xfrm"), isTurned(transform) { return true }
            default:
                return true
            }
        }
        return false
    }

    /// Whether an `a:xfrm` turns or flips what it frames.
    static func isTurned(_ transform: XMLElement) -> Bool {
        (Int(transform.attribute("rot") ?? "") ?? 0) != 0
            || ["1", "true"].contains(transform.attribute("flipH") ?? "")
            || ["1", "true"].contains(transform.attribute("flipV") ?? "")
    }

    /// A chart's kinds, 3-D, labels, fills, lines and legend that Libretto draws more simply.
    static func isSimplified(chart root: XMLElement) -> Bool {
        guard let plot = descendant("plotArea", in: root) else { return false }
        let groups = plot.children.filter { element in
            chartKinds.contains { $0.0 == element.name } || roughChartGroups.contains(element.name)
        }
        if groups.contains(where: { roughChartGroups.contains($0.name) }) { return true }
        // More than one group is drawn only as columns with lines or areas over them.
        if groups.count > 1 {
            let combinable: Set<String> = ["barChart", "lineChart", "areaChart"]
            if !groups.allSatisfy({ combinable.contains($0.name) }) { return true }
            if groups.first?.firstChild(named: "barDir")?.attribute("val") == "bar" { return true }
            // On a second value axis.
            let axes = Set(groups.flatMap { $0.children(named: "axId").compactMap { $0.attribute("val") } })
            if axes.count > 2 { return true }
        }
        for group in groups {
            if group.firstChild(named: "varyColors")?.attribute("val") == "1", !["pieChart", "doughnutChart"].contains(group.name) {
                return true
            }
            for series in group.children(named: "ser") {
                if series.firstChild(named: "trendline") != nil || series.firstChild(named: "errBars") != nil { return true }
                if series.firstChild(named: "dPt") != nil,
                   !["pieChart", "doughnutChart", "barChart", "scatterChart", "bubbleChart"].contains(group.name) { return true }
                for fill in descendants("gradFill", in: series) {
                    if let path = fill.firstChild(named: "path"), path.attribute("path") != "circle" { return true }
                    if gradient(fill) == nil { return true }
                }
                if let properties = series.firstChild(named: "spPr"),
                   properties.children.contains(where: { ["pattFill", "blipFill", "effectLst"].contains($0.name) && !$0.children.isEmpty }) {
                    return true
                }
            }
            for labels in descendants("dLbls", in: group) where labels.firstChild(named: "delete")?.attribute("val") != "1" {
                if ["txPr", "spPr", "layout", "leaderLines", "extLst"].contains(where: { descendant($0, in: labels) != nil }) {
                    return true
                }
                for name in ["showLegendKey", "showLeaderLines"] {
                    if descendants(name, in: labels).contains(where: { ["1", "true"].contains($0.attribute("val") ?? "1") }) {
                        return true
                    }
                }
            }
        }
        if let legend = descendant("legend", in: root),
           ["txPr", "gradFill", "pattFill", "effectLst"].contains(where: { descendant($0, in: legend) != nil }) { return true }
        return false
    }

    /// Whether data is a picture every platform decodes: PNG, JPEG, GIF, BMP or TIFF, but not EMF or WMF.
    public static func isRasterPicture(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(4))
        guard bytes.count == 4 else { return false }
        return bytes == [0x89, 0x50, 0x4E, 0x47] || bytes.starts(with: [0xFF, 0xD8]) || bytes.starts(with: [0x47, 0x49, 0x46])
            || bytes.starts(with: [0x42, 0x4D]) || bytes == [0x49, 0x49, 0x2A, 0x00] || bytes == [0x4D, 0x4D, 0x00, 0x2A]
    }

    /// A cache's points, in their order, gaps left empty.
    static func points(in element: XMLElement?) -> [String] {
        guard let element, let cache = descendant("numCache", in: element) ?? descendant("strCache", in: element)
                ?? element.firstChild(named: "numLit") ?? element.firstChild(named: "strLit") else { return [] }
        let count = cache.firstChild(named: "ptCount")?.attribute("val").flatMap(Int.init) ?? 0
        var result = Array(repeating: "", count: (0...1_048_576).contains(count) ? count : 0)
        for point in cache.children(named: "pt") {
            guard let index = point.attribute("idx").flatMap({ Int($0) }), (0..<1_048_576).contains(index) else { continue }
            if index >= result.count { result.append(contentsOf: repeatElement("", count: index + 1 - result.count)) }
            result[index] = point.firstChild(named: "v")?.text ?? ""
        }
        return result
    }

    // MARK: - Helpers

    public static func descendant(_ name: String, in element: XMLElement) -> XMLElement? {
        for child in element.children {
            if child.name == name { return child }
            if let found = descendant(name, in: child) { return found }
        }
        return nil
    }

    public static func descendants(_ name: String, in element: XMLElement) -> [XMLElement] {
        element.children.flatMap { child in (child.name == name ? [child] : []) + descendants(name, in: child) }
    }
}
