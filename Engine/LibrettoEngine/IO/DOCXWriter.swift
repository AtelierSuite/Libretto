import Foundation

/// Writes a `WordDocument` back into its package.
///
/// The main document part is regenerated from the model, with every element
/// Libretto kept but does not model written back where it was read. The
/// other parts are written back as they were read, apart from the styles and
/// numbering parts, which gain whatever styles and lists were added.
public enum DOCXWriter: Sendable {
    public static func data(from document: WordDocument) throws -> Data {
        var parts = document.package.parts
        document.writeProperties(to: &parts)
        var package = PackageEditor(parts: parts, documentPath: document.package.documentPath)

        parts[document.package.documentPath] = Data(documentXML(document).utf8)
        package.parts = parts

        if !document.numbering.added.isEmpty { package.addLists(document.numbering) }
        if !document.styles.added.isEmpty || !document.styles.addedTableStyles.isEmpty
            || document.styles.styles.values.contains(where: { $0.isCreated || $0.isModified }) {
            package.addStyles(document.styles)
        }
        for (id, media) in document.package.addedMedia.sorted(by: { $0.key < $1.key }) {
            package.addMedia(media, relationshipID: id)
        }
        for (id, address) in document.package.addedLinks.sorted(by: { $0.key < $1.key }) {
            package.addLink(address, relationshipID: id)
        }
        for (id, text) in document.headerFooters.sorted(by: { $0.key < $1.key }) where text.isEdited {
            package.writeHeaderFooter(text, relationshipID: id, existing: document.package.relationships[id],
                                      styles: document.styles)
        }
        for kind in NoteKind.allCases {
            let notes = document.notes.filter { $0.kind == kind }
            if notes != document.originalNotes.filter({ $0.kind == kind }) {
                package.writeNotes(notes, kind: kind, styles: document.styles)
            }
        }
        if document.comments != document.originalComments {
            package.writeComments(document.comments, styles: document.styles)
        }
        if document.trackRevisions != document.originalTrackRevisions {
            package.editSettings { settings in
                settings.children(named: "trackRevisions").forEach(settings.removeChild)
                if document.trackRevisions { settings.insertChild(.word("trackRevisions"), at: settings.children.count) }
            }
        }
        if document.evenAndOddHeaders != document.originalEvenAndOddHeaders {
            package.editSettings { settings in
                settings.children(named: "evenAndOddHeaders").forEach(settings.removeChild)
                if document.evenAndOddHeaders { settings.insertChild(.word("evenAndOddHeaders"), at: settings.children.count) }
            }
        }
        package.finish()

        // Content types first, then the package relationships: some readers
        // expect to find them at the front.
        let first = ["[Content_Types].xml", "_rels/.rels"]
        let rest = package.parts.keys.filter { !first.contains($0) }.sorted()
        let entries: [(path: String, data: Data)] = (first + rest).compactMap { path in
            guard let data = package.parts[path] else { return nil }
            return (path: path, data: data)
        }
        return try ZipArchive.archive(entries: entries)
    }

    // MARK: - Main part

    private static func anchoringDrawings(in blocks: [Block]) -> [Block] {
        guard blocks.contains(where: { block in
            guard case .paragraph(let paragraph) = block else { return false }
            return paragraph.inlines.contains { if case .image(let image) = $0.content { image.page != nil } else { false } }
        }) else { return blocks }
        let starts = PagesConverter.pageStarts(in: blocks)
        guard starts.count > 1 else { return blocks }
        var targets = [Int: Int]()
        var page = 0
        for (index, block) in blocks.enumerated() {
            while page + 1 < starts.count, starts[page + 1] <= index { page += 1 }
            if case .paragraph = block, targets[page] == nil { targets[page] = index }
        }
        var result = blocks
        var moved = [Int: [Inline]]()
        for (index, block) in blocks.enumerated() {
            guard case .paragraph(var paragraph) = block else { continue }
            paragraph.inlines.removeAll { inline in
                guard case .image(let image) = inline.content, let page = image.page,
                      let target = targets[page], target != index else { return false }
                moved[target, default: []].append(inline)
                return true
            }
            result[index] = .paragraph(paragraph)
        }
        for (index, drawings) in moved {
            guard case .paragraph(var paragraph) = result[index] else { continue }
            paragraph.inlines.insert(contentsOf: drawings, at: 0)
            result[index] = .paragraph(paragraph)
        }
        return result
    }

    public static func documentXML(_ document: WordDocument) -> String {
        var output = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        var attributes = document.package.rootAttributesXML
        // Parts Libretto generates use these prefixes; declare any the file did not.
        for (prefix, uri) in OOXML.standardNamespaces.sorted(by: { $0.key < $1.key })
        where document.package.namespaces[prefix] == nil {
            attributes += " xmlns:\(prefix)=\"\(uri)\""
        }
        output += "<w:document\(attributes)><w:body>"
        let body = FieldBalancer.balanced(anchoringDrawings(in: document.body))
        var writer = BodyWriter()
        for block in body { writer.write(block) }
        output += writer.output
        output += document.trailingXML.joined()
        output += DOCXPatcher.sectionPropertiesXML(for: document.pageSetup)
        output += "</w:body></w:document>"
        return output
    }
}

/// Writes blocks, paragraphs and runs as WordprocessingML.
public struct BodyWriter: Sendable {
    public private(set) var output = ""
    private var pictureID = 1000
    /// IDs for tracked changes made in Libretto, well above any Word gives out.
    private var revisionID = 900_000

    /// A tracked change's attributes: as read, or, for one made in Libretto, a new ID with its author and date.
    private mutating func attributes(of revision: Revision) -> String {
        guard revision.attributesXML.isEmpty else { return revision.attributesXML }
        revisionID += 1
        var result = " w:id=\"\(revisionID)\" w:author=\"\(XMLLite.escape(revision.author ?? ""))\""
        if let date = revision.date { result += " w:date=\"\(XMLLite.escape(date))\"" }
        return result
    }

    public mutating func write(_ block: Block) {
        output += block.leadingXML.joined()
        switch block {
        case .paragraph(let paragraph): write(paragraph)
        case .table(let table): write(table)
        case .preserved(let preserved): output += preserved.xml
        }
    }

    // MARK: Paragraphs

    private mutating func write(_ paragraph: Paragraph) {
        if let original = paragraph.originalXML, paragraph.inlines == paragraph.originalInlines,
           paragraph.properties == paragraph.originalProperties ?? ParagraphProperties(),
           paragraph.markRevision == paragraph.originalMarkRevision, paragraph.section?.isChanged != true {
            output += original
            return
        }
        output += "<w:p\(paragraph.attributesXML)>"
        let markAttributes = paragraph.markRevision.map { attributes(of: $0) }
        if let pPr = DOCXPatcher.paragraphPropertiesXML(for: paragraph, markRevisionAttributes: markAttributes) {
            output += pPr
        }

        var openLink: Hyperlink?
        var openRevision: Revision?
        var openRun: RunFormat?
        func closeRun() {
            if openRun != nil { output += "</w:r>" }
            openRun = nil
        }
        func closeRevision() {
            closeRun()
            if let revision = openRevision { output += "</w:\(revision.kind.rawValue)>" }
            openRevision = nil
        }
        func closeLink() {
            closeRevision()
            if openLink != nil { output += "</w:hyperlink>" }
            openLink = nil
        }

        for inline in paragraph.inlines {
            let link = inline.hyperlink?.isFieldResult == true ? nil : inline.hyperlink
            if link != openLink {
                closeLink()
                if let link {
                    output += "<w:hyperlink\(link.attributesXML)>"
                    openLink = link
                }
            }
            if inline.revision != openRevision {
                closeRevision()
                if let revision = inline.revision {
                    output += "<w:\(revision.kind.rawValue)\(attributes(of: revision))>"
                    openRevision = revision
                }
            }
            if case .paragraphChild(let xml, _) = inline.content {
                closeRun()
                output += xml
                continue
            }
            // A field's characters and code each have a run of their own, as Word writes them.
            if case .runChild(let xml, _) = inline.content, xml.contains("fldChar") || xml.contains("instrText") {
                closeRun()
                output += "<w:r>"
                if let rPr = DOCXPatcher.runPropertiesXML(for: inline.format) { output += rPr }
                output += runContent(inline.content, isDeleted: openRevision.map { !$0.kind.adds } ?? false)
                output += "</w:r>"
                continue
            }
            if openRun != inline.format {
                closeRun()
                output += "<w:r>"
                if let rPr = DOCXPatcher.runPropertiesXML(for: inline.format) { output += rPr }
                openRun = inline.format
            }
            output += runContent(inline.content, isDeleted: openRevision.map { !$0.kind.adds } ?? false)
        }
        closeLink()
        output += "</w:p>"
    }

    private mutating func runContent(_ content: InlineContent, isDeleted: Bool = false) -> String {
        switch content {
        case .text(let text) where isDeleted:
            return "<w:delText xml:space=\"preserve\">\(XMLLite.escape(text))</w:delText>"
        case .runChild(let xml, _) where isDeleted:
            // A deleted field's code is deleted field code.
            return xml.replacing(#/^<(\w+:)?instrText\b/#) { "<\($0.output.1 ?? "")delInstrText" }
                .replacing(#/</(\w+:)?instrText>$/#) { "</\($0.output.1 ?? "")delInstrText>" }
        case .text(let text) where text.contains("\u{2011}") || text.contains("\u{00AD}"):
            // Word's own non-breaking and optional hyphens, between the text around them.
            var output = ""
            var pending = ""
            func flush() {
                if !pending.isEmpty { output += "<w:t xml:space=\"preserve\">\(XMLLite.escape(pending))</w:t>" }
                pending = ""
            }
            for character in text {
                switch character {
                case "\u{2011}": flush(); output += "<w:noBreakHyphen/>"
                case "\u{00AD}": flush(); output += "<w:softHyphen/>"
                default: pending.append(character)
                }
            }
            flush()
            return output
        case .text(let text):
            return "<w:t xml:space=\"preserve\">\(XMLLite.escape(text))</w:t>"
        case .tab:
            return "<w:tab/>"
        case .lineBreak:
            return "<w:br/>"
        case .pageBreak:
            return "<w:br w:type=\"page\"/>"
        case .columnBreak:
            return "<w:br w:type=\"column\"/>"
        case .note(let reference):
            return reference.xml
        case .image(let image):
            // A picture standing in for an object is the object, written back as it was.
            if let xml = image.xml, !image.isEdited || image.isStandIn { return xml }
            pictureID += 1
            return DrawingWriter.xml(for: image, id: pictureID)
        case .runChild(let xml, _), .paragraphChild(let xml, _):
            return xml
        }
    }

    // MARK: Tables

    private mutating func write(_ table: Table) {
        if table.isUnchanged, let original = table.originalXML {
            output += original
            return
        }
        output += "<w:tbl>"
        output += table.preservedPropertiesXML ?? Self.defaultTableProperties
        output += "<w:tblGrid>"
        for width in table.gridColumns { output += "<w:gridCol w:w=\"\(width)\"/>" }
        output += table.gridChangeXML ?? ""
        output += "</w:tblGrid>"
        for row in table.rows {
            output += "<w:tr>"
            output += row.exceptionsXML ?? ""
            output += row.preservedPropertiesXML ?? (row.isHeader ? "<w:trPr><w:tblHeader/></w:trPr>" : "")
            var column = 0
            for cell in row.cells {
                output += "<w:tc>"
                if let tcPr = cell.preservedPropertiesXML {
                    output += tcPr
                } else {
                    let width = table.gridColumns.dropFirst(column).prefix(cell.gridSpan).reduce(0, +)
                    output += "<w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/></w:tcPr>"
                }
                column += cell.gridSpan
                for block in cell.blocks { write(block) }
                output += "</w:tc>"
            }
            output += "</w:tr>"
        }
        output += "</w:tbl>"
    }

    /// Tables Libretto inserts draw their own borders, so they look the same
    /// in any document, whatever table styles it defines.
    public static let defaultTableProperties = """
        <w:tblPr><w:tblW w:w="5000" w:type="pct"/><w:tblBorders>\
        <w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        <w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        <w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        <w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        <w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        <w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
        </w:tblBorders><w:tblLook w:val="04A0" w:firstRow="1" w:lastRow="0" w:firstColumn="1" \
        w:lastColumn="0" w:noHBand="0" w:noVBand="1"/></w:tblPr>
        """

    public init(output: String = "") {
        self.output = output
    }
}

// MARK: - Drawings

/// A drawing written afresh: in line or anchored, at its size, cropped,
/// wrapped and placed, around the graphic it held — the picture, or a shape.
public enum DrawingWriter: Sendable {
    nonisolated(unsafe) private static let graphicPattern = #/<(?<prefix>[\w.\-]+):graphic\b.*</\k<prefix>:graphic>/#.dotMatchesNewlines()
    private static func properties(for image: InlineImage, id: Int) -> String {
        let fallback = "<wp:docPr id=\"\(id)\" name=\"Picture \(id)\"/>"
        let original = image.xml.flatMap { xml -> String? in
            let namespaces = DOCXPatcher.namespaceBindings(for: xml)
            guard let drawing = XMLLite.fragment(xml, namespaces: namespaces),
                  let container = drawing.children.first(where: { $0.name == "anchor" || $0.name == "inline" }),
                  let properties = container.firstChild(named: "docPr") else { return nil }
            return XMLLite.serialize(properties, inheritedNamespaces: namespaces)
        } ?? fallback
        return DOCXPatcher.editing(original) { updateProperties($0, image: image) } ?? original
    }

    private static func updateProperties(_ properties: XMLElement, image: InlineImage) {
        if let alt = image.altText, alt != (properties.attribute("descr") ?? properties.attribute("title")) {
            properties.setAttribute("descr", alt)
        }
        if image.clickLinkEdited || (image.xml == nil && image.clickRelationshipID != nil) {
            updateClick(properties, id: image.clickRelationshipID)
        }
        updateDecorative(properties, image: image)
        if let page = image.page, image.xml == nil {
            let list = properties.firstChild(named: "extLst")
            let xml = """
                <a:ext uri="{377167CA-DC20-4CB4-A408-22BCA39FAD33}">\
                <lib:fixedPage xmlns:lib="urn:atelier:libretto:drawing" val="\(page)"/></a:ext>
                """
            let parent = list ?? properties
            if let node = XMLLite.fragment(list == nil ? "<a:extLst>\(xml)</a:extLst>" : xml, namespaces: OOXML.standardNamespaces) {
                parent.insertChild(node, at: parent.children.count)
            }
        }
    }

    private static func updateClick(_ properties: XMLElement, id: String?) {
        let click = properties.firstChild(named: "hlinkClick")
        if let id {
            if let click {
                if click.attribute("id") != id {
                    click.setAttribute(click.attribute("id") == nil ? "r:id" : "id", id)
                    click.setAttribute("action", nil)
                }
            } else if let node = XMLLite.fragment("<a:hlinkClick/>", namespaces: OOXML.standardNamespaces) {
                node.setAttribute("r:id", id)
                properties.insertChild(node, at: 0)
            }
        } else if let click {
            properties.removeChild(click)
        }
    }

    private static func updateDecorative(_ properties: XMLElement, image: InlineImage) {
        let list = properties.firstChild(named: "extLst")
        if let flag = list?.children.compactMap({ $0.firstChild(named: "decorative") }).first {
            flag.setAttribute("val", image.isDecorative ? "1" : "0")
        } else if image.isDecorative {
            let xml = """
                <a:ext uri="{C183D7F6-B498-43B3-948B-1728B52AA6E4}">\
                <adec:decorative xmlns:adec="http://schemas.microsoft.com/office/drawing/2017/decorative" val="1"/></a:ext>
                """
            let parent = list ?? properties
            let fragment = list == nil ? "<a:extLst>\(xml)</a:extLst>" : xml
            if let node = XMLLite.fragment(fragment, namespaces: OOXML.standardNamespaces) {
                parent.insertChild(node, at: parent.children.count)
            }
        }
    }

    private static func updateTransform(_ element: XMLElement, image: InlineImage) {
        let angle = image.rotation.truncatingRemainder(dividingBy: 360)
        element.setAttribute("rot", angle.isFinite && angle != 0 ? String(Int((angle * 60_000).rounded())) : nil)
        element.setAttribute("flipH", image.flipsHorizontally ? "1" : nil)
        element.setAttribute("flipV", image.flipsVertically ? "1" : nil)
    }

    static func updatingPicture(_ image: InlineImage, transform: Bool) -> String? {
        guard let xml = image.xml, !image.isEdited else { return nil }
        let namespaces = DOCXPatcher.namespaceBindings(for: xml)
        guard let drawing = XMLLite.fragment(xml, namespaces: namespaces),
              let container = drawing.children.first(where: { $0.name == "anchor" || $0.name == "inline" }) else { return nil }
        if transform {
            guard let shape = container.firstDescendant(atPath: "graphic/graphicData/pic/spPr") else { return nil }
            let element: XMLElement
            if let existing = shape.firstChild(named: "xfrm") {
                element = existing
            } else {
                guard let new = XMLLite.fragment("<a:xfrm/>", namespaces: OOXML.standardNamespaces) else { return nil }
                shape.insertChild(new, at: 0)
                element = new
            }
            updateTransform(element, image: image)
        } else {
            guard let properties = container.firstChild(named: "docPr") else { return nil }
            updateProperties(properties, image: image)
        }
        return XMLLite.serialize(drawing, inheritedNamespaces: namespaces)
    }

    public static func xml(for image: InlineImage, id fallbackID: Int) -> String {
        let cx = Int(image.width * 12_700)
        let cy = Int(image.height * 12_700)
        let made: String
        if case .shape(let shape) = image.object {
            made = shapeGraphic(shape)
        } else if case .chart = image.object {
            made = #"<a:graphic><a:graphicData uri="\#(DrawingObjectReader.chartURI)"><c:chart xmlns:c="\#(DrawingObjectReader.chartURI)" r:id="\#(XMLLite.escape(image.relationshipID))"/></a:graphicData></a:graphic>"#
        } else {
            made = pictureGraphic(relationshipID: image.relationshipID, id: fallbackID, frame: image.pictureStyle)
        }
        var graphic = image.xml.flatMap { xml in xml.firstMatch(of: graphicPattern).map { String($0.output.0) } } ?? made
        graphic = resized(graphic, cx: cx, cy: cy, image: image)
        if case .shape(let shape) = image.object, image.xml != nil {
            if shape.text != shape.originalText { graphic = retexted(graphic, shape) }
            if shape.fillHex != shape.originalFillHex || shape.lineHex != shape.originalLineHex {
                graphic = recolored(graphic, shape)
            }
        }
        let common = """
            <wp:extent cx="\(cx)" cy="\(cy)"/><wp:effectExtent l="0" t="0" r="0" b="0"/>
            """
        let tail = """
            \(properties(for: image, id: fallbackID))\
            <wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr>\(graphic)
            """
        guard image.wrap != .inline else {
            return "<w:drawing><wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\">\(common)\(tail)</wp:inline></w:drawing>"
        }
        let horizontal: String
        let horizontalFrom = image.isHorizontalFromPage ? "page" : "margin"
        if let alignment = image.alignment {
            let value = alignment == .center ? "center" : alignment == .trailing ? "right" : "left"
            horizontal = "<wp:positionH relativeFrom=\"\(horizontalFrom)\"><wp:align>\(value)</wp:align></wp:positionH>"
        } else {
            horizontal = "<wp:positionH relativeFrom=\"\(horizontalFrom)\"><wp:posOffset>\(Int(image.horizontalOffset * 12_700))</wp:posOffset></wp:positionH>"
        }
        let vertical = "<wp:positionV relativeFrom=\"\(image.verticalAnchor.rawValue)\"><wp:posOffset>\(Int(image.verticalOffset * 12_700))</wp:posOffset></wp:positionV>"
        let polygon = Self.polygon(image.wrapPolygon ?? .frame)
        let wrap: String
        switch image.wrap {
        case .square: wrap = "<wp:wrapSquare wrapText=\"\(image.wrapSide.rawValue)\"/>"
        case .tight, .through:
            let element = image.wrap == .tight ? "wp:wrapTight" : "wp:wrapThrough"
            wrap = "<\(element) wrapText=\"\(image.wrapSide.rawValue)\">\(polygon)</\(element)>"
        case .topAndBottom: wrap = "<wp:wrapTopAndBottom/>"
        default: wrap = "<wp:wrapNone/>"
        }
        func relative(_ size: InlineImage.RelativeSize?, _ axis: String, _ dimension: String) -> String {
            guard let size else { return "" }
            let value = Int((size.factor * 100_000).rounded())
            return """
                <wp14:sizeRel\(axis) xmlns:wp14="http://schemas.microsoft.com/office/word/2010/wordprocessingDrawing" \
                relativeFrom="\(XMLLite.escape(size.origin))"><wp14:pct\(dimension)>\(value)</wp14:pct\(dimension)></wp14:sizeRel\(axis)>
                """
        }
        let sizes = relative(image.relativeWidth, "H", "Width") + relative(image.relativeHeight, "V", "Height")
        let behind = image.wrap == .behindText ? "1" : "0"
        let distances = image.wrapDistances
        func emu(_ points: Double) -> Int { Int((points * 12_700).rounded()) }
        return """
            <w:drawing><wp:anchor distT="\(emu(distances.top))" distB="\(emu(distances.bottom))" \
            distL="\(emu(distances.left))" distR="\(emu(distances.right))" simplePos="0" \
            relativeHeight="\(image.stackingOrder)" behindDoc="\(behind)" locked="0" \
            layoutInCell="\(image.layoutInCell ? 1 : 0)" allowOverlap="\(image.allowsOverlap ? 1 : 0)">\
            <wp:simplePos x="0" y="0"/>\(horizontal)\(vertical)\(common)\(wrap)\(tail)\(sizes)</wp:anchor></w:drawing>
            """
    }

    /// `wp:wrapPolygon`, in Word's 21600ths of the picture.
    static func polygon(_ polygon: WrapPolygon) -> String {
        let points = polygon.points.enumerated().map { index, point in
            let x = Int((point.x * WrapPolygon.unitsPerPicture).rounded())
            let y = Int((point.y * WrapPolygon.unitsPerPicture).rounded())
            return "<wp:\(index == 0 ? "start" : "lineTo") x=\"\(x)\" y=\"\(y)\"/>"
        }
        return "<wp:wrapPolygon edited=\"\(polygon.isEdited ? 1 : 0)\">\(points.joined())</wp:wrapPolygon>"
    }

    /// A shape's graphic, for a shape or text box inserted in Libretto.
    public static func shapeGraphic(_ shape: ShapeSpec) -> String {
        let angle = shape.rotation.truncatingRemainder(dividingBy: 360)
        let rotation = angle.isFinite && angle != 0 ? " rot=\"\(Int((angle * 60_000).rounded()))\"" : ""
        let fill = shape.fillHex.map { "<a:solidFill><a:srgbClr val=\"\($0)\"/></a:solidFill>" } ?? "<a:noFill/>"
        let line = shape.lineHex.map {
            "<a:ln w=\"\(Int(shape.lineWidth * 12_700))\"><a:solidFill><a:srgbClr val=\"\($0)\"/></a:solidFill></a:ln>"
        } ?? "<a:ln><a:noFill/></a:ln>"
        let text = shape.text.isEmpty && !shape.isTextBox
            ? "" : "<wps:txbx><w:txbxContent>\(textParagraphs(shape, pPr: nil, rPr: nil))</w:txbxContent></wps:txbx>"
        return """
            <a:graphic><a:graphicData uri="\(DrawingObjectReader.shapeURI)"><wps:wsp>\
            <wps:cNvSpPr\(shape.isTextBox ? " txBox=\"1\"" : "")/><wps:spPr><a:xfrm\(rotation)><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm>\
            \(geometry(shape))\(fill)\(line)</wps:spPr>\(text)\
            <wps:bodyPr rot="0" vert="horz" wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720" \
            anchor="\(shape.isTextBox ? "t" : "ctr")"><a:noAutofit/></wps:bodyPr></wps:wsp></a:graphicData></a:graphic>
            """
    }

    /// A shape's outline: its own path, or a preset's.
    private static func geometry(_ shape: ShapeSpec) -> String {
        guard let outline = shape.outline else {
            return "<a:prstGeom prst=\"\(XMLLite.escape(shape.geometry))\"><a:avLst/></a:prstGeom>"
        }
        func emu(_ value: Double) -> Int { Int(exactly: (value * 12_700).rounded()) ?? 0 }
        func point(_ point: ShapePoint) -> String { "<a:pt x=\"\(emu(point.x))\" y=\"\(emu(point.y))\"/>" }
        let path = outline.elements.map { element in
            switch element {
            case .move(let to): "<a:moveTo>\(point(to))</a:moveTo>"
            case .line(let to): "<a:lnTo>\(point(to))</a:lnTo>"
            case .quadCurve(let to, let control): "<a:quadBezTo>\(point(control))\(point(to))</a:quadBezTo>"
            case .curve(let to, let control1, let control2): "<a:cubicBezTo>\(point(control1))\(point(control2))\(point(to))</a:cubicBezTo>"
            case .close: "<a:close/>"
            }
        }.joined()
        return "<a:custGeom><a:avLst/><a:gdLst/><a:ahLst/><a:cxnLst/><a:rect l=\"0\" t=\"0\" r=\"r\" b=\"b\"/><a:pathLst>"
            + "<a:path w=\"\(emu(outline.width))\" h=\"\(emu(outline.height))\">\(path)</a:path></a:pathLst></a:custGeom>"
    }

    /// A shape's text as the paragraphs of its text box.
    private static func textParagraphs(_ shape: ShapeSpec, pPr: String?, rPr: String?) -> String {
        if pPr == nil, rPr == nil, let paragraphs = shape.formattedParagraphs {
            // Text read with its own formatting keeps it.
            return paragraphs.map { paragraph in
                var properties = ""
                if paragraph.spaceBefore != 0 || paragraph.spaceAfter != 0 || paragraph.lineHeightMultiple != nil {
                    properties += "<w:spacing w:before=\"\(Int((paragraph.spaceBefore * 20).rounded()))\" "
                        + "w:after=\"\(Int((paragraph.spaceAfter * 20).rounded()))\""
                    if let multiple = paragraph.lineHeightMultiple {
                        properties += " w:line=\"\(Int((multiple * 240).rounded()))\" w:lineRule=\"auto\""
                    }
                    properties += "/>"
                }
                if let alignment = paragraph.alignment ?? (shape.isTextBox ? nil : .center) {
                    properties += "<w:jc w:val=\"\(alignment.rawValue)\"/>"
                }
                let runs = paragraph.runs.map { run in
                    let pieces = run.text.replacingOccurrences(of: "\u{2028}", with: "\n").components(separatedBy: "\n").map { line in
                        line.components(separatedBy: "\t").map { "<w:t xml:space=\"preserve\">\(XMLLite.escape($0))</w:t>" }
                            .joined(separator: "<w:tab/>")
                    }
                    let format = DOCXPatcher.runPropertiesXML(for: RunFormat(style: run.style)) ?? ""
                    return "<w:r>\(format)\(pieces.joined(separator: "<w:br/>"))</w:r>"
                }.joined()
                return "<w:p>\(properties.isEmpty ? "" : "<w:pPr>\(properties)</w:pPr>")\(runs)</w:p>"
            }.joined()
        }
        let color = shape.textColorHex ?? (shape.isTextBox || shape.fillHex == nil ? nil : "FFFFFF")
        let runProperties = rPr ?? color.map { "<w:rPr><w:color w:val=\"\($0)\"/></w:rPr>" } ?? ""
        let paragraphProperties = pPr ?? (shape.isTextBox ? "" : "<w:pPr><w:jc w:val=\"center\"/></w:pPr>")
        return shape.text.components(separatedBy: "\n").map { line in
            let run = line.isEmpty ? "" : "<w:r>\(runProperties)<w:t xml:space=\"preserve\">\(XMLLite.escape(line))</w:t></w:r>"
            return "<w:p>\(paragraphProperties)\(run)</w:p>"
        }.joined()
    }

    /// The graphic with its text box's text written afresh, in the formatting its first words had.
    private static func retexted(_ graphic: String, _ shape: ShapeSpec) -> String {
        DOCXPatcher.editing(graphic) { root in
            func find(_ element: XMLElement) -> XMLElement? {
                if element.name == "txbxContent" { return element }
                for child in element.children { if let found = find(child) { return found } }
                return nil
            }
            guard let content = find(root) else { return }
            let first = content.children.first { $0.name == "p" }
            let pPr = first?.firstChild(named: "pPr").flatMap { XMLLite.serialize($0, inheritedNamespaces: DOCXPatcher.namespaceBindings(for: graphic)) }
            let run = first?.children.first { $0.name == "r" }
            let rPr = run?.firstChild(named: "rPr").flatMap { XMLLite.serialize($0, inheritedNamespaces: DOCXPatcher.namespaceBindings(for: graphic)) }
            content.children.filter { $0.name == "p" }.forEach(content.removeChild)
            let xml = "<w:txbxContent>\(textParagraphs(shape, pPr: pPr, rPr: rPr))</w:txbxContent>"
            guard let fresh = XMLLite.fragment(xml, namespaces: DOCXPatcher.namespaceBindings(for: xml)) else { return }
            for paragraph in fresh.children { content.insertChild(paragraph, at: content.children.count) }
        } ?? graphic
    }

    private static func recolored(_ graphic: String, _ shape: ShapeSpec) -> String {
        let fills: Set<String> = ["noFill", "solidFill", "gradFill", "blipFill", "pattFill", "grpFill"]
        func fill(_ hex: String?, alpha: Double) -> XMLElement? {
            let solidity = alpha < 1 ? "<a:alpha val=\"\(Int((alpha * 100_000).rounded()))\"/>" : ""
            return XMLLite.fragment(
                hex.map { "<a:solidFill><a:srgbClr val=\"\($0)\">\(solidity)</a:srgbClr></a:solidFill>" } ?? "<a:noFill/>",
                namespaces: OOXML.standardNamespaces
            )
        }
        return DOCXPatcher.editing(graphic) { root in
            guard let properties = root.firstDescendant(atPath: "graphicData/wsp/spPr") else { return }
            func place(_ element: XMLElement, after names: Set<String>) {
                let index = properties.children.lastIndex { names.contains($0.name) }.map { $0 + 1 } ?? 0
                properties.insertChild(element, at: index)
            }
            if shape.fillHex != shape.originalFillHex, let element = fill(shape.fillHex, alpha: shape.fillAlpha) {
                properties.children.filter { fills.contains($0.name) }.forEach(properties.removeChild)
                place(element, after: ["xfrm", "custGeom", "prstGeom"])
            }
            if shape.lineHex != shape.originalLineHex, let element = fill(shape.lineHex, alpha: shape.lineAlpha) {
                if let line = properties.firstChild(named: "ln") {
                    line.children.filter { fills.contains($0.name) }.forEach(line.removeChild)
                    line.insertChild(element, at: 0)
                } else if let line = XMLLite.fragment("<a:ln/>", namespaces: OOXML.standardNamespaces) {
                    line.insertChild(element, at: 0)
                    place(line, after: fills.union(["xfrm", "custGeom", "prstGeom"]))
                }
            }
        } ?? graphic
    }

    /// A picture's graphic, for a picture inserted in Libretto.
    public static func pictureGraphic(relationshipID: String, id: Int, frame: ShapeSpec? = nil) -> String {
        """
        <a:graphic><a:graphicData uri="\(OOXML.pictureNamespace)"><pic:pic>\
        <pic:nvPicPr><pic:cNvPr id="\(id)" name="Picture \(id)"/><pic:cNvPicPr/></pic:nvPicPr>\
        <pic:blipFill><a:blip r:embed="\(relationshipID)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
        <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm>\
        \(geometry(frame ?? ShapeSpec()))</pic:spPr></pic:pic></a:graphicData></a:graphic>
        """
    }

    /// The graphic at a new size, and a picture's crop.
    private static func resized(_ graphic: String, cx: Int, cy: Int, image: InlineImage) -> String {
        let crop = image.crop
        return DOCXPatcher.editing(graphic) { root in
            func visit(_ element: XMLElement) {
                if element.name == "wgp" {
                    // The enclosing extent scales the group. Child frames stay in group coordinates.
                    if let extent = element.firstDescendant(atPath: "grpSpPr/xfrm/ext") {
                        extent.setAttribute("cx", String(cx))
                        extent.setAttribute("cy", String(cy))
                    }
                    return
                }
                if element.name == "xfrm", element.parent?.name == "spPr", image.object == nil {
                    updateTransform(element, image: image)
                }
                if element.name == "ext", element.parent?.name == "xfrm" {
                    element.setAttribute("cx", String(cx))
                    element.setAttribute("cy", String(cy))
                }
                if element.name == "blipFill" {
                    element.children(named: "srcRect").forEach(element.removeChild)
                    if !crop.isEmpty, let blip = element.children.firstIndex(where: { $0.name == "blip" }) {
                        let source = XMLElement(name: "srcRect", qualifiedName: "a:srcRect", attributes: [:], qualifiedAttributes: [:])
                        for (name, value) in [("l", crop.left), ("t", crop.top), ("r", crop.right), ("b", crop.bottom)] where value > 0 {
                            source.setAttribute(name, String(Int(value * 100_000)))
                        }
                        element.insertChild(source, at: blip + 1)
                    }
                }
                element.children.forEach(visit)
            }
            visit(root)
        } ?? graphic
    }
}

// MARK: - Headers and footers

/// A header or footer's text as paragraphs: a line each, with the page
/// number and page count as fields Word fills in.
public enum HeaderFooterWriter: Sendable {
    public static func paragraphsXML(_ text: HeaderFooterText, styleID: String?) -> String {
        paragraphs(text, styleID: styleID).joined()
    }

    public static func paragraphs(_ text: HeaderFooterText, styleID: String?) -> [String] {
        let base = text.paragraphPropertiesXML ?? (styleID.map { "<w:pPr><w:pStyle w:val=\"\(XMLLite.escape($0))\"/></w:pPr>" }
            ?? "<w:pPr/>")
        let pPr = DOCXPatcher.editing(base) { pPr in
            pPr.children(named: "jc").forEach(pPr.removeChild)
            if text.alignment != .leading {
                pPr.insertChild(.word("jc", ["val": text.alignment.rawValue]), at: pPr.children.count)
            }
            pPr.sortChildren(by: DOCXPatcher.paragraphPropertyOrder)
        }.flatMap { $0 == "<w:pPr/>" ? nil : $0 } ?? ""
        let rPr = text.runPropertiesXML ?? ""
        return text.text.components(separatedBy: "\n").map { line in
            var output = "<w:p>\(pPr)"
            var remaining = Substring(line)
            while !remaining.isEmpty {
                let fields = [(HeaderFooterText.pageNumberPlaceholder, "PAGE"), (HeaderFooterText.pageCountPlaceholder, "NUMPAGES")]
                let next = fields.compactMap { field in remaining.range(of: field.0).map { ($0, field) } }
                    .min { $0.0.lowerBound < $1.0.lowerBound }
                let plain = next.map { remaining[..<$0.0.lowerBound] } ?? remaining
                for (index, piece) in plain.components(separatedBy: "\t").enumerated() {
                    if index > 0 { output += "<w:r>\(rPr)<w:tab/></w:r>" }
                    if !piece.isEmpty { output += "<w:r>\(rPr)<w:t xml:space=\"preserve\">\(XMLLite.escape(piece))</w:t></w:r>" }
                }
                guard let (range, field) = next else { break }
                output += "<w:fldSimple w:instr=\" \(field.1) \"><w:r>\(rPr)<w:t>1</w:t></w:r></w:fldSimple>"
                remaining = remaining[range.upperBound...]
            }
            return output + "</w:p>"
        }
    }
}

// MARK: - Notes

public enum NoteWriter: Sendable {
    /// A `w:footnote` or `w:endnote`, a paragraph per line, the first led by the note's number.
    public static func xml(_ note: Note, textStyle: String?, referenceStyle: String?) -> String {
        let name = note.kind.rawValue
        if !note.paragraphs.isEmpty {
            var writer = BodyWriter()
            note.paragraphs.forEach { writer.write(.paragraph($0)) }
            return "<w:\(name) w:id=\"\(XMLLite.escape(note.id))\">\(writer.output)</w:\(name)>"
        }
        let pPr = note.paragraphPropertiesXML ?? textStyle.map { "<w:pPr><w:pStyle w:val=\"\($0)\"/></w:pPr>" } ?? ""
        let markProperties = referenceStyle.map { "<w:rPr><w:rStyle w:val=\"\($0)\"/></w:rPr>" }
            ?? "<w:rPr><w:vertAlign w:val=\"superscript\"/></w:rPr>"
        let rPr = note.runPropertiesXML ?? ""
        let paragraphs = note.text.components(separatedBy: "\n").enumerated().map { index, line in
            let mark = index == 0 ? "<w:r>\(markProperties)<w:\(name)Ref/></w:r>" : ""
            let text = index == 0 ? " " + line : line
            let run = text.isEmpty ? "" : "<w:r>\(rPr)<w:t xml:space=\"preserve\">\(XMLLite.escape(text))</w:t></w:r>"
            return "<w:p>\(pPr)\(mark)\(run)</w:p>"
        }.joined()
        return "<w:\(name) w:id=\"\(XMLLite.escape(note.id))\">\(paragraphs)</w:\(name)>"
    }
}

// MARK: - Comments

public enum CommentWriter: Sendable {
    /// A `w:comment`, a paragraph per line, the last carrying the comment's paragraph ID.
    public static func xml(_ comment: Comment, paragraphStyle: String?, referenceStyle: String?) -> String {
        var attributes = " w:id=\"\(XMLLite.escape(comment.id))\" w:author=\"\(XMLLite.escape(comment.author))\""
        if let date = comment.date { attributes += " w:date=\"\(XMLLite.escape(date))\"" }
        if let initials = comment.initials { attributes += " w:initials=\"\(XMLLite.escape(initials))\"" }
        if var paragraphs = Optional(comment.paragraphs), !paragraphs.isEmpty {
            // Its last paragraph's ID is what resolving and replying go by.
            if let paraID = comment.paraID, !paragraphs[paragraphs.count - 1].attributesXML.contains("\"\(paraID)\"") {
                paragraphs[paragraphs.count - 1].attributesXML = " w14:paraId=\"\(paraID)\" w14:textId=\"77777777\""
                paragraphs[paragraphs.count - 1].originalXML = nil
            }
            var writer = BodyWriter()
            paragraphs.forEach { writer.write(.paragraph($0)) }
            return "<w:comment\(attributes)>\(writer.output)</w:comment>"
        }
        let lines = comment.text.components(separatedBy: "\n")
        let pPr = paragraphStyle.map { "<w:pPr><w:pStyle w:val=\"\($0)\"/></w:pPr>" } ?? ""
        let rPr = referenceStyle.map { "<w:rPr><w:rStyle w:val=\"\($0)\"/></w:rPr>" } ?? ""
        let paragraphs = lines.enumerated().map { index, line in
            let paraID = index == lines.count - 1 ? comment.paraID : nil
            let id = paraID.map { " w14:paraId=\"\($0)\" w14:textId=\"77777777\"" } ?? ""
            let mark = index == 0 ? "<w:r>\(rPr)<w:annotationRef/></w:r>" : ""
            let text = line.isEmpty ? "" : "<w:r><w:t xml:space=\"preserve\">\(XMLLite.escape(line))</w:t></w:r>"
            return "<w:p\(id)>\(pPr)\(mark)\(text)</w:p>"
        }.joined()
        return "<w:comment\(attributes)>\(paragraphs)</w:comment>"
    }
}

// MARK: - Fields

/// Removes field characters left without their partners.
///
/// A field is a begin, a separator and an end, each in a run of its own,
/// with the field's code between the first two. In the editor they ride on
/// the characters around them, and deleting those characters can take one
/// part of a field and leave another; Word treats a document with half a
/// field as damaged.
public enum FieldBalancer: Sendable {
    private enum Part {
        case begin, separate, end, code
    }

    private static func part(of inline: Inline) -> Part? {
        guard case .runChild(let xml, _) = inline.content else { return nil }
        if xml.contains("fldCharType=\"begin\"") { return .begin }
        if xml.contains("fldCharType=\"separate\"") { return .separate }
        if xml.contains("fldCharType=\"end\"") { return .end }
        if xml.contains("instrText") { return .code }
        return nil
    }

    public static func balanced(_ body: [Block]) -> [Block] {
        // First pass: which field parts, numbered in reading order, have partners.
        var parts: [Part] = []
        visit(body) { inline in if let part = part(of: inline) { parts.append(part) } }
        guard !parts.isEmpty else { return body }

        var keep = [Bool](repeating: false, count: parts.count)
        // Each open field: its begin, and its separator once seen.
        var stack: [(begin: Int, separate: Int?, codes: [Int])] = []
        for (index, part) in parts.enumerated() {
            switch part {
            case .begin:
                stack.append((index, nil, []))
            case .code:
                if stack.last?.separate == nil, !stack.isEmpty { stack[stack.count - 1].codes.append(index) }
            case .separate:
                if stack.last?.separate == nil, !stack.isEmpty { stack[stack.count - 1].separate = index }
            case .end:
                guard let field = stack.popLast() else { continue }
                keep[field.begin] = true
                keep[index] = true
                if let separate = field.separate { keep[separate] = true }
                field.codes.forEach { keep[$0] = true }
            }
        }
        guard keep.contains(false) else { return body }

        var counter = 0
        return transform(body) { inlines in
            inlines.filter { inline in
                guard part(of: inline) != nil else { return true }
                defer { counter += 1 }
                return keep[counter]
            }
        }
    }

    private static func visit(_ blocks: [Block], _ body: (Inline) -> Void) {
        for block in blocks {
            switch block {
            case .paragraph(let paragraph): paragraph.inlines.forEach(body)
            case .table(let table):
                for row in table.rows { for cell in row.cells { visit(cell.blocks, body) } }
            case .preserved: continue
            }
        }
    }

    private static func transform(_ blocks: [Block], _ change: ([Inline]) -> [Inline]) -> [Block] {
        blocks.map { block in
            switch block {
            case .paragraph(var paragraph):
                paragraph.inlines = change(paragraph.inlines)
                return .paragraph(paragraph)
            case .table(var table):
                // Reading order: rows, then cells, then their content.
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        table.rows[row].cells[cell].blocks = transform(table.rows[row].cells[cell].blocks, change)
                    }
                }
                return .table(table)
            case .preserved:
                return block
            }
        }
    }
}

// MARK: - Package parts

/// Adds parts, relationships and content types to a package being written.
private struct PackageEditor {
    var parts: [String: Data]
    let documentPath: String
    private var relationships: [String] = []
    private var overrides: [String] = []
    private var defaults: [String: String] = [:]

    init(parts: [String: Data], documentPath: String) {
        self.parts = parts
        self.documentPath = documentPath
    }

    private var relationshipsPath: String { DOCXPaths.relationshipsPath(for: documentPath) }

    private var existingRelationships: [String: DocumentPackage.Relationship] {
        DOCXReader.relationships(at: relationshipsPath, in: parts)
    }

    /// The path of the part a relationship type points at, creating it from
    /// `empty` if the package has none.
    private mutating func partPath(ofType type: String, defaultName: String, contentType: String, empty: String)
        -> String {
        if let existing = existingRelationships.values.first(where: { $0.type == type && !$0.isExternal }) {
            return DOCXPaths.resolve(existing.target, relativeTo: documentPath)
        }
        let path = DOCXPaths.resolve(defaultName, relativeTo: documentPath)
        parts[path] = Data(empty.utf8)
        // Named rather than numbered, so it cannot collide with the file's own IDs.
        let id = "rIdLibretto" + defaultName.replacingOccurrences(of: ".xml", with: "").capitalized
        relationships.append("<Relationship Id=\"\(id)\" Type=\"\(type)\" Target=\"\(defaultName)\"/>")
        overrides.append("<Override PartName=\"/\(path)\" ContentType=\"\(contentType)\"/>")
        return path
    }

    private mutating func edit(_ path: String, _ change: (XMLElement) -> Void) {
        guard let data = parts[path], let root = try? XMLLite.parse(data) else { return }
        change(root)
        guard let xml = XMLLite.serialize(root) else { return }
        parts[path] = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" + xml).utf8)
    }

    mutating func addLists(_ numbering: NumberingDefinitions) {
        let path = partPath(
            ofType: OOXML.numberingType, defaultName: "numbering.xml", contentType: OOXML.numberingContentType,
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w:numbering xmlns:w=\"\(OOXML.wordNamespace)\"></w:numbering>"
        )
        edit(path) { root in
            let namespaces = ["w": root.sourceNamespaceBinding(forPrefix: "w") ?? OOXML.wordNamespace]
            for list in numbering.added {
                let overrides = (numbering.overrides[list.numberingID] ?? [:]).sorted { $0.key < $1.key }.map { level, start in
                    "<w:lvlOverride w:ilvl=\"\(level)\"><w:startOverride w:val=\"\(start)\"/></w:lvlOverride>"
                }.joined()
                let instance = """
                    <w:num w:numId="\(list.numberingID)"><w:abstractNumId w:val="\(list.abstractID)"/>\(overrides)</w:num>
                    """
                if !list.isNewDefinition {
                    if let element = XMLLite.fragment(instance, namespaces: namespaces) {
                        let index = root.children.firstIndex { $0.name == "numIdMacAtCleanup" }
                        root.insertChild(element, at: index ?? root.children.count)
                    }
                    continue
                }
                let levels = (numbering.abstracts[list.abstractID] ?? [:]).sorted { $0.key < $1.key }.map { index, level in
                    """
                    <w:lvl w:ilvl="\(index)"><w:start w:val="\(level.start)"/><w:numFmt w:val="\(level.format)"/>\
                    <w:lvlText w:val="\(XMLLite.escape(level.text))"/><w:lvlJc w:val="left"/>\
                    <w:pPr><w:ind w:left="\(level.indentLeft ?? 720)" w:hanging="\(level.hanging ?? 360)"/></w:pPr></w:lvl>
                    """
                }.joined()
                let abstract = """
                    <w:abstractNum w:abstractNumId="\(list.abstractID)">\
                    <w:multiLevelType w:val="hybridMultilevel"/>\(levels)</w:abstractNum>
                    """
                // Abstract definitions all come before the first instance.
                if let element = XMLLite.fragment(abstract, namespaces: namespaces) {
                    let index = root.children.firstIndex { $0.name == "num" || $0.name == "numIdMacAtCleanup" }
                    root.insertChild(element, at: index ?? root.children.count)
                }
                if let element = XMLLite.fragment(instance, namespaces: namespaces) {
                    let index = root.children.firstIndex { $0.name == "numIdMacAtCleanup" }
                    root.insertChild(element, at: index ?? root.children.count)
                }
            }
        }
    }

    mutating func addStyles(_ styles: StyleSheet) {
        let path = partPath(
            ofType: OOXML.stylesType, defaultName: "styles.xml",
            contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml",
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w:styles xmlns:w=\"\(OOXML.wordNamespace)\"></w:styles>"
        )
        edit(path) { root in
            let namespaces = ["w": root.sourceNamespaceBinding(forPrefix: "w") ?? OOXML.wordNamespace]
            for choice in styles.added {
                let id = styles.styleID(for: choice) ?? choice.defaultID
                let xml = BuiltInStyles.xml(for: choice)
                    .replacingOccurrences(of: "w:styleId=\"\(choice.defaultID)\"", with: "w:styleId=\"\(id)\"")
                    .replacingOccurrences(of: " w:default=\"1\"", with: "")
                if let element = XMLLite.fragment(xml, namespaces: namespaces) {
                    root.insertChild(element, at: root.children.count)
                }
            }
            for builtIn in styles.addedTableStyles {
                var xml = builtIn.xml
                if styles.styles["TableNormal"] == nil {
                    xml = xml.replacingOccurrences(of: "<w:basedOn w:val=\"TableNormal\"/>", with: "")
                }
                if let element = XMLLite.fragment(xml, namespaces: namespaces) {
                    root.insertChild(element, at: root.children.count)
                }
            }
            // Styles made in Libretto, then styles whose definitions changed.
            for style in styles.styles.values.filter(\.isCreated).sorted(by: { $0.id < $1.id }) {
                var xml = "<w:style w:type=\"paragraph\" w:customStyle=\"1\" w:styleId=\"\(XMLLite.escape(style.id))\">"
                xml += "<w:name w:val=\"\(XMLLite.escape(style.name))\"/>"
                if let basedOn = style.basedOn { xml += "<w:basedOn w:val=\"\(XMLLite.escape(basedOn))\"/>" }
                if let next = style.next { xml += "<w:next w:val=\"\(XMLLite.escape(next))\"/>" }
                xml += "<w:qFormat/>"
                xml += DOCXPatcher.paragraphPropertiesXML(for: Paragraph(properties: style.paragraphProperties)) ?? ""
                xml += DOCXPatcher.runPropertiesXML(for: RunFormat(style: style.runStyle)) ?? ""
                xml += "</w:style>"
                if let element = XMLLite.fragment(xml, namespaces: namespaces) {
                    root.insertChild(element, at: root.children.count)
                }
            }
            let modified = Dictionary(
                styles.styles.values.filter(\.isModified).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
            )
            guard !modified.isEmpty else { return }
            for element in root.children(named: "style") {
                guard let id = element.attribute("styleId"), let style = modified[id] else { continue }
                let pPr = DOCXPatcher.paragraphPropertiesXML(for: Paragraph(
                    properties: style.paragraphProperties, originalProperties: style.originalParagraphProperties,
                    preservedPropertiesXML: style.paragraphPropertiesXML
                ))
                var format = RunFormat(style: style.runStyle, original: style.originalRunStyle)
                format.preservedPropertiesXML = style.runPropertiesXML
                let rPr = DOCXPatcher.runPropertiesXML(for: format)
                element.children.filter { $0.name == "pPr" || $0.name == "rPr" }.forEach(element.removeChild)
                let scope = root.namespaceDeclarations.merging(namespaces) { own, _ in own }
                for xml in [pPr, rPr].compactMap({ $0 }) {
                    if let child = XMLLite.fragment(xml, namespaces: DOCXPatcher.usedBindings(for: xml, in: scope)) {
                        element.insertChild(child, at: element.children.count)
                    }
                }
                element.sortChildren(by: DOCXPatcher.styleOrder)
            }
        }
    }

    mutating func addMedia(_ media: DocumentPackage.AddedMedia, relationshipID: String) {
        parts[media.path] = media.data
        let target = media.path.hasPrefix("word/") ? String(media.path.dropFirst("word/".count)) : "/" + media.path
        if media.contentType == "application/vnd.openxmlformats-officedocument.drawingml.chart+xml" {
            let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart"
            relationships.append(#"<Relationship Id="\#(relationshipID)" Type="\#(type)" Target="\#(target)"/>"#)
            overrides.append(#"<Override PartName="/\#(media.path)" ContentType="\#(media.contentType)"/>"#)
            return
        }
        relationships.append("<Relationship Id=\"\(relationshipID)\" Type=\"\(OOXML.imageType)\" Target=\"\(target)\"/>")
        defaults[media.fileExtension.lowercased()] = media.contentType
    }

    /// Writes a header or footer part afresh from its text: over the part it
    /// came from, keeping that part's root and anything that is not content,
    /// or as a new part.
    mutating func writeHeaderFooter(
        _ text: HeaderFooterText, relationshipID: String, existing: DocumentPackage.Relationship?, styles: StyleSheet
    ) {
        let name = text.isFooter ? "ftr" : "hdr"
        let styleName = text.isFooter ? "footer" : "header"
        let styleID = styles.styles.values.first { $0.kind == .paragraph && $0.name.lowercased() == styleName }?.id
        let content: Set<String> = ["p", "tbl", "sdt", "customXml"]
        if let existing, !existing.isExternal {
            let path = DOCXPaths.resolve(existing.target, relativeTo: documentPath)
            edit(path) { root in
                let namespaces = DOCXPatcher.usedBindings(
                    for: HeaderFooterWriter.paragraphsXML(text, styleID: styleID), in: root.namespaceDeclarations
                )
                let index = root.children.firstIndex { content.contains($0.name) } ?? root.children.count
                root.children.filter { content.contains($0.name) }.forEach(root.removeChild)
                for (offset, xml) in HeaderFooterWriter.paragraphs(text, styleID: styleID).enumerated() {
                    if let element = XMLLite.fragment(xml, namespaces: namespaces) {
                        root.insertChild(element, at: index + offset)
                    }
                }
            }
            return
        }
        var number = 1
        let stem = text.isFooter ? "footer" : "header"
        while parts["word/\(stem)\(number).xml"] != nil { number += 1 }
        let file = "\(stem)\(number).xml"
        let path = DOCXPaths.resolve(file, relativeTo: documentPath)
        let declarations = OOXML.standardNamespaces.sorted { $0.key < $1.key }
            .map { " xmlns:\($0.key)=\"\($0.value)\"" }.joined()
        parts[path] = Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:\(name)\(declarations)>\(HeaderFooterWriter.paragraphsXML(text, styleID: styleID))</w:\(name)>
            """.utf8)
        let type = text.isFooter ? OOXML.footerType : OOXML.headerType
        relationships.append("<Relationship Id=\"\(relationshipID)\" Type=\"\(type)\" Target=\"\(file)\"/>")
        let contentType = text.isFooter ? OOXML.footerContentType : OOXML.headerContentType
        overrides.append("<Override PartName=\"/\(path)\" ContentType=\"\(contentType)\"/>")
    }

    /// Writes the comments part: comments untouched as they were read, the
    /// rest afresh; and Word's extensions to it, which say which comments are
    /// resolved and which reply to which.
    mutating func writeComments(_ comments: [Comment], styles: StyleSheet) {
        let path = partPath(
            ofType: OOXML.commentsType, defaultName: "comments.xml", contentType: OOXML.commentsContentType,
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w:comments xmlns:w=\"\(OOXML.wordNamespace)\" xmlns:w14=\"\(OOXML.w14Namespace)\"></w:comments>"
        )
        let paragraphStyle = styles.styles["CommentText"] != nil ? "CommentText" : nil
        let referenceStyle = styles.styles["CommentReference"] != nil ? "CommentReference" : nil
        edit(path) { root in
            var namespaces = root.namespaceDeclarations
            namespaces["w"] = namespaces["w"] ?? OOXML.wordNamespace
            if namespaces["w14"] == nil {
                root.declareNamespaces(["w14": OOXML.w14Namespace])
                namespaces["w14"] = OOXML.w14Namespace
            }
            let existing = Dictionary(
                root.children(named: "comment").compactMap { element in element.attribute("id").map { ($0, element) } },
                uniquingKeysWith: { first, _ in first }
            )
            root.children(named: "comment").forEach(root.removeChild)
            for comment in comments {
                // Resolving a comment from before paragraph IDs gives it one, which it must be written with.
                let keepsID = comment.paraID.map { comment.originalXML?.contains("\"\($0)\"") ?? false } ?? true
                if let element = existing[comment.id], comment.text == comment.originalText,
                   comment.originalXML != nil, keepsID {
                    root.insertChild(element, at: root.children.count)
                } else if let element = XMLLite.fragment(
                    CommentWriter.xml(comment, paragraphStyle: paragraphStyle, referenceStyle: referenceStyle),
                    namespaces: namespaces.filter { !$0.key.isEmpty }
                ) {
                    root.insertChild(element, at: root.children.count)
                }
            }
        }

        let extended = comments.filter { $0.paraID != nil }
        guard !extended.isEmpty else { return }
        let extendedPath = partPath(
            ofType: OOXML.commentsExtendedType, defaultName: "commentsExtended.xml",
            contentType: OOXML.commentsExtendedContentType,
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w15:commentsEx xmlns:w15=\"\(OOXML.w15Namespace)\"></w15:commentsEx>"
        )
        edit(extendedPath) { root in
            let prefix = root.namespaceDeclarations.first { $0.value == OOXML.w15Namespace }?.key ?? "w15"
            root.children(named: "commentEx").forEach(root.removeChild)
            for comment in extended {
                guard let paraID = comment.paraID else { continue }
                var attributes = ["paraId": paraID, "done": comment.isDone ? "1" : "0"]
                if let parent = comment.parentParaID { attributes["paraIdParent"] = parent }
                let element = XMLElement(
                    name: "commentEx", qualifiedName: "\(prefix):commentEx", attributes: attributes,
                    qualifiedAttributes: Dictionary(uniqueKeysWithValues: attributes.map { ("\(prefix):\($0.key)", $0.value) })
                )
                root.insertChild(element, at: root.children.count)
            }
        }
    }

    /// Writes a footnotes or endnotes part: notes untouched as they were read,
    /// the rest afresh. A new part starts with the separators Word expects.
    mutating func writeNotes(_ notes: [Note], kind: NoteKind, styles: StyleSheet) {
        let type = OOXML.notesType(kind)
        let name = kind.rawValue
        let isNew = !existingRelationships.values.contains { $0.type == type && !$0.isExternal }
        let separators = ["separator": -1, "continuationSeparator": 0].sorted { $0.value < $1.value }.map { type, id in
            """
            <w:\(name) w:type="\(type)" w:id="\(id)"><w:p><w:pPr><w:spacing w:after="0" w:line="240" \
            w:lineRule="auto"/></w:pPr><w:r><w:\(type)/></w:r></w:p></w:\(name)>
            """
        }.joined()
        let path = partPath(
            ofType: type, defaultName: "\(name)s.xml", contentType: OOXML.notesContentType(kind),
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w:\(name)s xmlns:w=\"\(OOXML.wordNamespace)\">\(separators)</w:\(name)s>"
        )
        let textStyle = styles.styles.values.first { $0.kind == .paragraph && $0.name.lowercased() == "\(name) text" }?.id
        let referenceStyle = styles.styles.values
            .first { $0.kind == .character && $0.name.lowercased() == "\(name) reference" }?.id
        edit(path) { root in
            var namespaces = root.namespaceDeclarations.filter { !$0.key.isEmpty }
            namespaces["w"] = namespaces["w"] ?? OOXML.wordNamespace
            let existing = Dictionary(
                root.children(named: name).compactMap { element in element.attribute("id").map { ($0, element) } },
                uniquingKeysWith: { first, _ in first }
            )
            root.children(named: name).filter { ($0.attribute("type") ?? "normal") == "normal" }.forEach(root.removeChild)
            for note in notes {
                if let element = existing[note.id], note.text == note.originalText, note.originalXML != nil {
                    root.insertChild(element, at: root.children.count)
                } else if let element = XMLLite.fragment(
                    NoteWriter.xml(note, textStyle: textStyle, referenceStyle: referenceStyle), namespaces: namespaces
                ) {
                    root.insertChild(element, at: root.children.count)
                }
            }
        }
        if isNew {
            // Word looks for the separators by the IDs the settings name.
            editSettings { settings in
                guard settings.firstChild(named: "\(name)Pr") == nil,
                      let properties = XMLLite.fragment(
                          "<w:\(name)Pr><w:\(name) w:id=\"-1\"/><w:\(name) w:id=\"0\"/></w:\(name)Pr>",
                          namespaces: ["w": settings.sourceNamespaceBinding(forPrefix: "w") ?? OOXML.wordNamespace]
                      ) else { return }
                settings.insertChild(properties, at: settings.children.count)
            }
        }
    }

    /// Edits the settings part, making one if the package has none.
    mutating func editSettings(_ change: (XMLElement) -> Void) {
        let path = partPath(
            ofType: OOXML.settingsType, defaultName: "settings.xml",
            contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml",
            empty: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<w:settings xmlns:w=\"\(OOXML.wordNamespace)\"></w:settings>"
        )
        edit(path) { root in
            change(root)
            root.sortChildren(by: DOCXPatcher.settingsOrder)
        }
    }

    mutating func addLink(_ address: String, relationshipID: String) {
        relationships.append("""
            <Relationship Id="\(relationshipID)" Type="\(OOXML.hyperlinkType)" \
            Target="\(XMLLite.escape(address))" TargetMode="External"/>
            """)
    }

    /// Writes the relationships and content types gathered along the way.
    mutating func finish() {
        if !relationships.isEmpty {
            let existing = parts[relationshipsPath].map { String(decoding: $0, as: UTF8.self) }
                ?? "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<Relationships xmlns=\"\(OOXML.packageRelationshipsNamespace)\"></Relationships>"
            parts[relationshipsPath] = Data(Self.insert(relationships.joined(), before: "</Relationships>", in: existing).utf8)
        }
        guard let data = parts["[Content_Types].xml"] else { return }
        var types = String(decoding: data, as: UTF8.self)
        var additions = overrides
        for (fileExtension, contentType) in defaults.sorted(by: { $0.key < $1.key })
        where !types.lowercased().contains("extension=\"\(fileExtension)\"") {
            additions.insert("<Default Extension=\"\(fileExtension)\" ContentType=\"\(contentType)\"/>", at: 0)
        }
        guard !additions.isEmpty else { return }
        types = Self.insert(additions.joined(), before: "</Types>", in: types)
        parts["[Content_Types].xml"] = Data(types.utf8)
    }

    private static func insert(_ addition: String, before closing: String, in xml: String) -> String {
        guard let range = xml.range(of: closing, options: .backwards) else { return xml }
        var result = xml
        result.insert(contentsOf: addition, at: range.lowerBound)
        return result
    }
}
