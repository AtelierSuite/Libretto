import Foundation
import LibrettoEngine

/// Turns a document into what the page draws and edits: the web's counterpart
/// of `DocumentRenderer` and `Typography`, making the same decisions about
/// styles, fonts, colours, list labels and table looks, but describing them as
/// JSON for the browser to lay out rather than as attributed text.
///
/// Paragraphs become runs of text, each naming the inline it was rendered from
/// (its *reference*), so that reading the page's edits back keeps what the text
/// does not show: formatting, links, tracked changes, fields and the XML they
/// came from, as the attributed text's boxes keep them on Apple platforms.
/// Markers, such as bookmarks and comment ranges, ride on the run after them.
///
/// Run and paragraph looks are shared through tables, as most text in a
/// document looks like the text around it.
struct WebRenderer {
    let document: WordDocument
    /// Each run's inline, by reference.
    private(set) var references: [Inline] = []
    /// Run looks, by index, and the index of each.
    private var runStyles: [[String: Any]] = []
    private var runStyleIndex: [String: Int] = [:]
    /// The pictures the document shows, by relationship ID.
    private(set) var pictures: Set<String> = []
    private(set) var marginMedia: [String: (path: String, id: String)] = [:]
    private var marginPath: String?
    private var pictureSetup = PageSetup()
    private var counter: ListCounter
    private let noteSeries: NoteNumbering.PageSeries
    private let noteNumbers: [String: String]

    init(document: WordDocument) {
        self.document = document
        counter = ListCounter(styles: document.styles, numbering: document.numbering)
        noteSeries = NoteNumbering.pageSeries(in: document)
        noteNumbers = NoteNumbering.numbers(in: document)
    }

    /// The whole document: its blocks, the run looks they use, and its sections.
    mutating func render() -> [String: Any] {
        var setups = document.body.compactMap { block -> PageSetup? in
            if case .paragraph(let paragraph) = block { return paragraph.section }
            return nil
        }.makeIterator()
        pictureSetup = setups.next() ?? document.pageSetup
        let blocks = document.body.enumerated().map { index, block in
            let rendered: [String: Any]
            if case .table(var table) = block {
                let columns = pictureSetup.columnFrames(width: pictureSetup.contentWidth)
                if let span = table.pageSpan(in: pictureSetup) {
                    table.preferredWidth = span.width
                    table.preferredFraction = nil
                    var result = self.table(table, available: span.width)
                    result["pageX"] = span.offset
                    rendered = result
                } else {
                    rendered = self.table(table, available: columns.map(\.width).min())
                }
            } else {
                rendered = self.block(document.body, at: index)
            }
            if case .paragraph(let paragraph) = block, paragraph.section != nil {
                pictureSetup = setups.next() ?? document.pageSetup
            }
            return rendered
        }
        let defaults = defaults()
        let renderedSections = sections()
        var separators: [String: Any] = [:]
        for separator in document.noteSeparators {
            let key = separator.kind.rawValue + (separator.continuation ? "Continued" : "")
            separators[key] = ["rule": separator.rule, "text": FormattedText.plainText(of: separator.paragraphs)] as [String: Any]
        }
        return [
            "noteSeparators": separators,
            "notes": Dictionary(document.notes.map { ($0.key, $0.text) }, uniquingKeysWith: { first, _ in first }),
            "blocks": blocks,
            "noteSeries": noteSeries.labels,
            "runStyles": runStyles,
            "sections": renderedSections,
            "evenAndOdd": document.evenAndOddHeaders,
            "defaults": defaults,
        ]
    }

    // MARK: - Blocks

    private mutating func block(_ blocks: [Block], at index: Int, cell: CellAppearance? = nil) -> [String: Any] {
        switch blocks[index] {
        case .paragraph(let paragraph):
            return self.paragraph(paragraph, in: blocks, at: index, cell: cell)
        case .table(let table):
            return self.table(table)
        case .preserved(let preserved):
            if preserved.content.count == 1, case .table(let table) = preserved.content[0] {
                let count = references.count
                let width = pictureSetup.hasColumns ? pictureSetup.columnFrames(width: pictureSetup.contentWidth).map(\.width).min() : nil
                let rendered = self.table(table, available: width)
                references.removeLast(references.count - count)
                return ["k": "x", "id": preserved.id.uuidString, "t": preserved.displayText, "table": rendered]
            }
            if preserved.kind == .contentControl, preserved.content.count == 1,
               case .paragraph(let paragraph) = preserved.content[0], paragraph.inlines.count == 1,
               case .image(let image) = paragraph.inlines[0].content {
                return ["k": "x", "id": preserved.id.uuidString, "t": preserved.displayText, "picture": picture(image)]
            }
            return [
                "k": "x", "id": preserved.id.uuidString,
                "t": preserved.displayText.isEmpty
                    ? String(localized: "Block.Preserved.Placeholder", bundle: .engine) : preserved.displayText,
            ]
        }
    }

    private mutating func paragraph(_ paragraph: Paragraph, in blocks: [Block], at index: Int, cell: CellAppearance? = nil) -> [String: Any] {
        var styles = document.styles
        if let cell {
            // A table style's formatting sits above the document's defaults and below its styles.
            styles.defaultRunStyle = styles.defaultRunStyle.merged(with: cell.condition.runStyle)
            styles.defaultParagraphProperties = cell.paragraphDefaults(
                styles.defaultParagraphProperties, first: index == 0, last: index == blocks.count - 1
            )
        }
        let direct = paragraph.properties
        var resolved = styles.resolvedParagraphProperties(direct)
        if let cell, index > 0, index == blocks.count - 1 {
            styles.defaultParagraphProperties = cell.paragraphDefaults(
                document.styles.defaultParagraphProperties, first: false, last: false
            )
        }
        let spacing = styles.paragraphSpacing(resolved, in: blocks, at: index)
        resolved.spacingBefore = spacing.before
        resolved.spacingAfter = spacing.after
        var output: [String: Any] = ["k": "p", "id": paragraph.id.uuidString]
        let label = counter.label(for: direct)
        output["s"] = paragraphLook(direct: direct, resolved: resolved, isListItem: label != nil)
        if let label {
            output["l"] = label
            let level = ListCounter.listReference(resolved).flatMap { document.numbering.level($0.level, of: $0.numberingID) }
            if let id = level?.pictureID, let marker = document.numbering.pictures[id], let path = document.numbering.picturePart {
                let key = "@bullet/\(id)"
                marginMedia[key] = (path, marker.relationshipID)
                output["bullet"] = ["id": key, "w": marker.width, "h": marker.height] as [String: Any]
            }
            let first = paragraph.inlines.first(where: { !$0.content.isMarker })?.format.style ?? RunStyle()
            output["ls"] = runStyle(
                first.merged(with: level?.markerStyle ?? RunStyle()),
                paragraphStyleID: direct.styleID, styles: styles, background: cell?.fillHex
            )
        }
        if let styleID = direct.styleID ?? document.styles.defaultParagraphStyleID { output["st"] = styleID }
        if let level = document.styles.headingLevel(ofStyle: direct.styleID) { output["h"] = level }
        if resolved.mirrorsIndents == true { output["mi"] = true }
        if resolved.suppressesLineNumbers == true { output["sln"] = true }
        if resolved.pageBreakBefore == true { output["pb"] = true }
        if let page = paragraph.renderedPageHint { output["renderedPage"] = page }
        if resolved.keepNext == true { output["kn"] = true }
        if resolved.keepLines == true { output["kl"] = true }
        if let control = resolved.widowControl { output["wc"] = control }
        if let section = paragraph.section { output["sb"] = section.start.rawValue }

        var runs: [[String: Any]] = []
        var markers: [Int] = []
        let background = resolved.shadingHex ?? cell?.fillHex
        for inline in paragraph.inlines {
            let reference = references.count
            references.append(inline)
            if inline.content.isMarker {
                markers.append(reference)
                continue
            }
            var run: [String: Any] = ["r": reference]
            func look(_ face: FontScripts.Face? = nil) -> Int {
                var style = face?.applying(to: inline.format.style) ?? inline.format.style
                if face?.family != nil { style.eastAsianFontName = nil }
                return runStyle(style, paragraphStyleID: direct.styleID, styles: styles,
                                hyperlink: inline.hyperlink, background: background)
            }
            if !markers.isEmpty {
                run["m"] = markers
                markers = []
            }
            switch inline.content {
            case .text(let text):
                run["t"] = text.replacingOccurrences(of: "\n", with: TextCharacters.lineBreak)
            case .tab:
                run["k"] = "tab"
            case .lineBreak:
                run["k"] = "br"
            case .pageBreak:
                run["k"] = "page"
            case .columnBreak:
                run["k"] = "col"
            case .image(let image):
                run["k"] = "img"
                run.merge(picture(image)) { _, new in new }
            case .note(let note):
                let key = "\(note.kind.rawValue):\(note.id)"
                run["noteKey"] = key
                run["group"] = noteSeries.group[key]
                run["k"] = "tok"
                run["note"] = true
                run["t"] = Self.display(of: inline, noteNumbers: noteNumbers)
            case .paragraphChild where inline.displayImage != nil:
                run["k"] = "img"
                if let image = inline.displayImage { run.merge(picture(image)) { _, new in new } }
            case .paragraphChild(let xml, _) where Self.isEquation(xml):
                run["k"] = "tok"
                run["eq"] = true
                var namespaces = DOCXPatcher.namespaceBindings(for: xml)
                namespaces["m"] = LinearMath.namespace
                if let root = XMLLite.fragment(xml, namespaces: namespaces) {
                    styles.mathDefaults.resolving(resolved).applyToDisplayTree(root)
                    run["math"] = Self.math(root)
                }
                run["t"] = Self.display(of: inline, noteNumbers: noteNumbers)
            case .runChild, .paragraphChild:
                run["k"] = "tok"
                let display = Self.display(of: inline, noteNumbers: noteNumbers) ?? ""
                run["t"] = display
                if let ruby = inline.ruby {
                    run["s"] = runStyle(ruby.baseStyle, paragraphStyleID: direct.styleID, styles: styles,
                                        hyperlink: inline.hyperlink, background: background)
                    var guide: [String: Any] = [
                        "t": ruby.reading, "align": ruby.alignment,
                        "s": runStyle(ruby.readingStyle, paragraphStyleID: direct.styleID, styles: styles, background: background),
                    ]
                    if let raise = ruby.raise { guide["raise"] = Double(raise) / 2 }
                    run["ruby"] = guide
                } else if let rows = inline.combinedRows {
                    run["brackets"] = inline.combinedBrackets
                    run["rows"] = rows.map { row in
                        row.map { piece -> [String: Any] in
                            let style = runStyle(piece.format.style, paragraphStyleID: direct.styleID, styles: styles,
                                                 hyperlink: inline.hyperlink, background: background)
                            return ["t": piece.text, "s": style]
                        }
                    }
                } else if inline.displayRuns != nil {
                    // Its runs, each in its own formatting; the token is still one.
                    var pieces: [[String: Any]] = []
                    for piece in inline.displayPieces(display) {
                        let style = runStyle(piece.format.style, paragraphStyleID: direct.styleID, styles: styles,
                                             hyperlink: inline.hyperlink, background: background)
                        pieces.append(["t": piece.text, "s": style])
                    }
                    run["pc"] = pieces
                    if let compress = inline.rotatedCompression { run["rotatedCompression"] = compress }
                }
            }
            if let hyperlink = inline.hyperlink {
                if let url = hyperlink.url ?? hyperlink.relationshipID.flatMap(linkTarget) {
                    run["href"] = url.absoluteString
                } else if let anchor = hyperlink.anchor {
                    run["href"] = "#" + anchor
                }
            }
            if let revision = inline.revision {
                run["rev"] = ["k": revision.kind.adds ? "ins" : "del", "a": revision.author ?? ""]
            }
            if case .text = inline.content, let text = run["t"] as? String, !text.utf8.allSatisfy({ $0 < 128 }) {
                let resolved = styles.resolvedRunStyle(inline.format.style, paragraphStyleID: direct.styleID ?? styles.defaultParagraphStyleID)
                let parts = FontScripts.runs(text, style: resolved, styles: styles)
                if !parts.isEmpty {
                    var indices: [FontScripts.Face: Int] = [:]
                    for part in parts {
                        if indices[part.face] == nil { indices[part.face] = look(part.face) }
                        run["s"] = indices[part.face]
                        run["t"] = String(part.text)
                        runs.append(run)
                        run["m"] = nil
                    }
                    continue
                }
            }
            if run["s"] == nil { run["s"] = look() }
            runs.append(run)
        }
        output["r"] = runs
        if !markers.isEmpty { output["m"] = markers }
        if let revision = paragraph.markRevision {
            output["rev"] = ["k": revision.kind.adds ? "ins" : "del", "a": revision.author ?? ""]
        }
        return output
    }

    private static func math(_ node: LibrettoEngine.XMLElement) -> [String: Any] {
        var output: [String: Any] = ["k": node.name]
        if node.name == "t" { output["t"] = node.text }
        if MathGrid.startsAlignment(node) { output["alignmentPoint"] = true }
        if node.name == "r" {
            let text = node.children(named: "t").map(\.text).joined()
            let display = MathAlphabet(node).display(text)
            if display != text { output["glyphs"] = display }
        }
        if node.name == "m" || node.name == "eqArr" {
            let grid = MathGrid(node)
            output["grid"] = [
                "align": grid.alignment, "rowEm": grid.rowGapEm, "rowPt": grid.rowGapPoints,
                "colEm": grid.columnGapEm, "colPt": grid.columnGapPoints, "advance": grid.minimumAdvance,
            ] as [String: Any]
        }
        var properties: [String: String] = [:]
        var children: [[String: Any]] = []
        for child in node.children {
            if child.name.hasSuffix("Pr") {
                for property in child.children where property.name != "ctrlPr" {
                    properties[property.name] = property.attribute("val") ?? "1"
                    if let alignment = property.attribute("alnAt") { properties["alnAt"] = alignment }
                }
            } else {
                children.append(math(child))
            }
        }
        if !properties.isEmpty { output["p"] = properties }
        if !children.isEmpty { output["c"] = children }
        return output
    }

    nonisolated(unsafe) private static let equationPattern = #/^<(?:[\w.\-]+:)?oMath(?:Para)?\b/#

    /// Whether a kept element is an equation.
    static func isEquation(_ xml: String) -> Bool { xml.firstMatch(of: equationPattern) != nil }

    /// What a run that is not text shows, and so how long it is on the page: a
    /// note's number, an equation's linear form, a field's result. `nil` for text.
    static func display(of inline: Inline, noteNumbers: [String: String]) -> String? {
        switch inline.content {
        case .note(let note):
            return noteNumbers["\(note.kind.rawValue):\(note.id)"] ?? "*"
        case .paragraphChild(let xml, let display) where isEquation(xml):
            return display ?? LinearMath.linear(fromXML: xml)
        case .runChild(_, let display), .paragraphChild(_, let display):
            return display ?? ""
        default:
            return nil
        }
    }

    private func linkTarget(_ relationshipID: String) -> URL? {
        if let target = document.package.addedLinks[relationshipID] { return URL(string: target) }
        guard let relationship = document.package.relationships[relationshipID], relationship.isExternal else { return nil }
        return URL(string: relationship.target)
    }

    private mutating func mediaID(_ id: String) -> String {
        guard let path = marginPath else {
            pictures.insert(id)
            return id
        }
        let key = "@margin/\(path.utf8.count)/\(path)/\(id)"
        marginMedia[key] = (path, id)
        return key
    }

    private mutating func picture(_ source: InlineImage) -> [String: Any] {
        var image = source
        let margins = pictureSetup.layoutMargins
        (image.width, image.height) = source.resolvedSize(pageWidth: Double(pictureSetup.width) / 20,
            pageHeight: Double(pictureSetup.height) / 20, left: margins.left / 20, right: margins.right / 20,
            top: margins.top / 20, bottom: Double(pictureSetup.marginBottom) / 20)
        var output: [String: Any] = ["w": image.width, "h": image.height]
        if let alt = image.accessibleDescription { output["alt"] = alt }
        if let object = image.object {
            if image.isDecorative { output["decorative"] = true }
            switch object {
            case .shape(let shape):
                output["obj"] = "shape"
                output["text"] = shape.text
                output["shape"] = Self.describe(shape)
                if let fill = shape.fillHex { output["fill"] = colors(fill, isText: false) }
                if let line = shape.lineHex { output["line"] = colors(line, isText: false) }
            case .chart(let chart):
                output["obj"] = "chart"
                output["text"] = chart.title ?? ""
                var described: [String: Any] = [
                    "kind": chart.kind.rawValue, "cats": chart.categories, "stacked": chart.isStacked,
                    "series": chart.series.map { series -> [String: Any] in
                        var described: [String: Any] = ["n": series.name, "v": series.values]
                        if let width = series.barWidth {
                            described["barWidth"] = width
                            described["barOffset"] = series.barOffset
                        }
                        if !series.spans.isEmpty { described["spans"] = series.spans }
                        if let path = series.linePath { described["linePath"] = path }
                        if !series.missing.isEmpty { described["missing"] = series.missing.sorted() }
                        if !series.segments.isEmpty { described["segments"] = series.segments }
                        if let symbol = series.symbol {
                            func describeSymbol(_ item: ChartSpec.PointSymbol) -> [String: Any] {
                                var result: [String: Any] = ["name": item.name, "size": item.size, "vertices": item.vertices,
                                                             "hollow": item.hollow, "stroke": item.stroke]
                                result["fill"] = item.fill
                                result["outline"] = item.outline
                                if let picture = item.picture {
                                    let path = picture.chartPath
                                    let key = "@chart/\(path.utf8.count)/\(path)/\(picture.id)"
                                    marginMedia[key] = (path, picture.id)
                                    result["picture"] = key
                                }
                                return result
                            }
                            described["symbol"] = describeSymbol(symbol)
                            described["symbols"] = Dictionary(uniqueKeysWithValues: series.pointSymbols.map { (String($0.key), describeSymbol($0.value)) })
                            if series.hideLine { described["hideLine"] = true }
                        }
                        if !series.markers.isEmpty {
                            described["markers"] = series.markers.map { [Double($0.index), $0.x, $0.y, $0.size] }
                        }
                        if let color = series.colorHex { described["c"] = color }
                        if let kind = series.kind { described["k"] = kind.rawValue }
                        if let gradient = series.gradient { described["grad"] = Self.describe(gradient) }
                        if !series.pointGradients.isEmpty {
                            described["pg"] = Dictionary(uniqueKeysWithValues: series.pointGradients.map { (String($0.key), Self.describe($0.value)) })
                        }
                        if !series.pointColorsHex.isEmpty {
                            described["pc"] = Dictionary(uniqueKeysWithValues: series.pointColorsHex.map { (String($0.key), $0.value) })
                        }
                        return described
                    },
                ]
                if chart.kind == .doughnut { described["radii"] = chart.ringRadii }
                if let split = chart.pieSplit {
                    described["pieSplit"] = ["aspect": split.aspect, "lines": split.lines,
                                              "color": split.color, "width": split.lineWidth] as [String: Any]
                }
                let faces = chart.pieFaces
                if !faces.isEmpty {
                    if faces.contains(where: { $0.shade > 0 }) { described["pieShading"] = Self.describe(ChartSpec.pieShading) }
                    described["pieFaces"] = faces.map { [Double($0.ring), Double($0.index), $0.shade] + $0.points }
                }
                if !chart.dataLabels.isEmpty {
                    if chart.hasOutsideLabels { described["outsideLabels"] = true }
                    described["labels"] = chart.positionedLabels(width: image.width, height: image.height).map { label -> [Any] in
                        var values: [Any] = [label.text, label.x, label.y, label.dx, label.dy]
                        if label.shiftX != 0 || label.shiftY != 0 || label.edgeX || label.edgeY || label.leader != nil {
                            values += [label.shiftX, label.shiftY, label.edgeX, label.edgeY]
                            if let line = label.leader { values += [line.x, line.y, line.color, line.width] }
                        }
                        return values
                    }
                    if chart.kind == .radar { described["radarTop"] = chart.radarMaximum }
                }
                if let surface = chart.surface {
                    described["surface"] = [
                        "colors": surface.colors, "ranges": surface.ranges,
                        "marks": surface.marks.map { [Double($0.band)] + $0.points },
                        "labels": surface.labels.map { [$0.x, $0.y, $0.text] as [Any] },
                    ] as [String: Any]
                }
                if !chart.candles.isEmpty {
                    described["candles"] = chart.candles.map { candle -> [String: Any] in
                        var mark: [String: Any] = ["index": candle.index, "high": candle.high, "low": candle.low,
                                                  "close": candle.close, "width": candle.width, "fill": candle.fill]
                        mark["open"] = candle.open
                        return mark
                    }
                }
                if chart.percentAxis { described["percentAxis"] = true }
                if chart.secondaryPercentAxis { described["secondaryPercentAxis"] = true }
                if !chart.xTickLabels.isEmpty { described["xTickLabels"] = chart.xTickLabels }
                if !chart.yTickLabels.isEmpty { described["yTickLabels"] = chart.yTickLabels }
                if !chart.secondaryTickLabels.isEmpty { described["secondaryTickLabels"] = chart.secondaryTickLabels }
                if !chart.secondaryTicks.isEmpty {
                    described["secondaryTicks"] = chart.secondaryTicks
                    described["secondaryTickPositions"] = chart.secondaryTickPositions
                }
                if !chart.yTicks.isEmpty {
                    described["xTickPositions"] = chart.xTickPositions
                    described["yTickPositions"] = chart.yTickPositions
                    described["xTicks"] = chart.xTicks
                    described["yTicks"] = chart.yTicks
                }
                if chart.reversedCategories { described["reversedCategories"] = true }
                if chart.categoriesOnTicks { described["categoriesOnTicks"] = true }
                if chart.categoryLabelInterval != 1 { described["categoryLabelInterval"] = chart.categoryLabelInterval }
                if let title = chart.title { described["title"] = title }
                if let layout = chart.headingLayout(width: image.width, height: image.height) {
                    var heading: [String: Any] = [
                        "frame": [layout.x, layout.y, layout.width, layout.height], "inset": layout.inset,
                        "lines": layout.lines.map { line -> [String: Any] in
                            let runs = line.runs.map { run -> [Any] in
                                let font = run.font
                                return [run.value, font.size, font.color, font.bold, font.italic, font.family]
                            }
                            return ["advance": line.advance, "runs": runs]
                        },
                    ]
                    if let fill = layout.fill { heading["fill"] = fill }
                    if let border = layout.border { heading["border"] = border; heading["stroke"] = layout.borderWidth }
                    described["heading"] = heading
                }
                let legendLayout = chart.legendLayout(width: image.width, height: image.height)
                if let layout = chart.titleLayout(width: image.width, height: image.height, legendInset: legendLayout?.inset ?? 0) {
                    described["axisFrame"] = [layout.x, layout.y, layout.width, layout.height]
                    described["axisTitles"] = layout.labels.map { label -> [String: Any] in
                        let title = label.title
                        return ["text": title.text, "edge": title.edge, "size": title.size, "bold": title.bold,
                                "color": title.color, "rotation": title.rotation, "x": label.x, "y": label.y, "width": label.width]
                    }
                }
                if let legend = chart.legend, let layout = legendLayout {
                    described["legend"] = legend.rawValue
                    var info: [String: Any] = [
                        "frame": [layout.x, layout.y, layout.width, layout.height], "inset": layout.inset,
                        "entries": layout.entries.map { entry -> [Any] in
                            let text = entry.text
                            return [entry.index, entry.x, entry.y, entry.width, text.size, text.color, text.bold, text.italic, text.family]
                        },
                    ]
                    if let fill = layout.fill { info["fill"] = fill }
                    if let border = layout.border { info["border"] = border; info["stroke"] = layout.borderWidth }
                    described["legendLayout"] = info
                }
                output["chart"] = described
            case .diagram(let shapes):
                output["obj"] = "diagram"
                output["diagram"] = shapes.map(Self.describe)
                output["text"] = shapes.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
            case .group(let group):
                output["obj"] = "diagram"
                let members = group.shapes.map { shape in
                    var member = Self.describe(shape)
                    if let frame = shape.frame, let media = shape.media {
                        var item = InlineImage(relationshipID: "", width: frame.width, height: frame.height)
                        switch media {
                        case .picture(let id, _): item.relationshipID = id
                        case .chart(let chart): item.object = .chart(chart)
                        }
                        member["media"] = picture(item)
                    }
                    return member
                }
                output["group"] = ["w": group.width, "h": group.height, "shapes": members] as [String: Any]
                output["text"] = group.shapes.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
            }
        } else {
            output["id"] = mediaID(image.relationshipID)
            output["matrix"] = image.colorMatrix
            if let style = image.pictureStyle { output["frameStyle"] = Self.describe(style) }
            if image.softEdge > 0 { output["softEdge"] = image.softEdge }
            if let vector = image.svgRelationshipID {
                output["svg"] = mediaID(vector)
            }
            if !image.crop.isEmpty {
                output["crop"] = [image.crop.left, image.crop.top, image.crop.right, image.crop.bottom]
            }
            if image.rotation.truncatingRemainder(dividingBy: 360) != 0 { output["rot"] = image.rotation }
            if image.flipsHorizontally { output["fh"] = true }
            if image.flipsVertically { output["fv"] = true }
        }
        if image.isFloating {
            output["wrap"] = image.wrap.rawValue
            output["order"] = image.stackingOrder
            output["overlap"] = image.allowsOverlap
            if let alignment = image.alignment { output["align"] = alignment.rawValue }
            output["fx"] = image.horizontalOffset
            output["fy"] = image.verticalOffset
            if let page = image.page { output["fixedPage"] = min(Int(Int32.max), max(0, page)) }
            if image.isHorizontalFromPage { output["fp"] = true }
            output["fa"] = image.verticalAnchor.rawValue
            let distances = image.wrapDistances
            output["wd"] = [distances.top, distances.bottom, distances.left, distances.right]
            output["ws"] = image.wrapSide.rawValue
            if image.wrap.followsOutline {
                // What text keeps clear of, line by line, from the picture's top left corner.
                let outline = (image.wrapPolygon ?? .frame).exclusions(
                    x: 0, y: 0, width: image.width, height: image.height,
                    left: distances.left, right: distances.right, through: image.wrap == .through
                )
                output["wb"] = outline.map { [$0.minX, $0.minY, $0.maxX, $0.maxY] }
            }
        }
        return output
    }

    private static func describe(_ gradient: ShapeGradient) -> [String: Any] {
        var described: [String: Any] = [
            "stops": gradient.stops.map { [$0.position, $0.colorHex, $0.alpha] as [Any] },
            "turns": gradient.turnsWithShape,
        ]
        switch gradient.kind {
        case .linear(let angle, let scaled): described["lin"] = [angle, scaled ? 1 : 0]
        case .path(let focus, _): described["path"] = [focus.left, focus.top, focus.right, focus.bottom]
        }
        return described
    }

    /// A shape as the host needs it to draw it as the Mac does.
    private static func describe(_ shape: ShapeSpec) -> [String: Any] {
        var output: [String: Any] = ["g": shape.geometry, "lw": shape.lineWidth, "text": shape.text]
        if let fill = shape.fillHex { output["fill"] = fill }
        if let line = shape.lineHex { output["line"] = line }
        if shape.fillAlpha != 1 { output["fa"] = shape.fillAlpha }
        if shape.lineAlpha != 1 { output["la"] = shape.lineAlpha }
        if let dashes = shape.lineDashes, !dashes.isEmpty { output["dash"] = dashes }
        if shape.hasRoundCaps { output["caps"] = true }
        func head(_ end: ShapeLineEnd?) -> [String: Any]? {
            end.map { ["k": $0.kind.rawValue, "w": $0.width, "l": $0.length] }
        }
        if let start = head(shape.lineStart) { output["ls"] = start }
        if let end = head(shape.lineEnd) { output["le"] = end }
        if let color = shape.textColorHex { output["tc"] = color }
        if let size = shape.fontSize { output["fs"] = size }
        if shape.isTextBox { output["tb"] = true }
        if let frame = shape.frame { output["frame"] = [frame.x, frame.y, frame.width, frame.height] }
        if shape.rotation.truncatingRemainder(dividingBy: 360) != 0 { output["rot"] = shape.rotation }
        if shape.flipsHorizontally { output["fh"] = true }
        if shape.flipsVertically { output["fv"] = true }
        if shape.textDirection != .horizontal { output["td"] = shape.textDirection.rawValue }
        if let anchor = shape.textAnchor { output["ta"] = anchor.rawValue }
        if let insets = shape.textInsets { output["ti"] = [insets.left, insets.top, insets.right, insets.bottom] }
        if shape.textColumns > 1 {
            output["textColumns"] = shape.textColumns
            output["columnGap"] = shape.textColumnGap
            output["rtlColumns"] = shape.rightToLeftColumns
        }
        if let flow = shape.linkedText {
            output["previousBoxes"] = flow.areas.prefix(flow.index).map { [$0.width, $0.height] }
        }
        if let gradient = shape.gradient { output["grad"] = describe(gradient) }
        if let pattern = shape.pattern {
            var cells = ""
            for y in 0..<8 {
                for x in 0..<8 { cells += ShapePattern.isForeground(pattern.preset, x: x, y: y).map { $0 ? "1" : "0" } ?? "?" }
            }
            output["pat"] = ["fg": pattern.foregroundHex, "bg": pattern.backgroundHex, "cells": cells]
        }
        if let shadow = shape.shadow {
            output["shadow"] = [
                "b": shadow.blur, "x": shadow.offset.x, "y": shadow.offset.y, "c": shadow.colorHex, "a": shadow.alpha,
                "t": shadow.turnsWithShape,
            ] as [String: Any]
        }
        if let glow = shape.glow { output["glow"] = ["r": glow.radius, "c": glow.colorHex, "a": glow.alpha] as [String: Any] }
        if let directions = shape.connectorDirections {
            output["directions"] = directions.flatMap { [$0.x, $0.y] }
        }
        if let outline = shape.outline {
            output["outline"] = [
                "w": outline.width, "h": outline.height,
                "e": outline.elements.map { element -> [Any] in
                    switch element {
                    case .move(let to): return ["M", to.x, to.y]
                    case .line(let to): return ["L", to.x, to.y]
                    case .quadCurve(let to, let control): return ["Q", to.x, to.y, control.x, control.y]
                    case .curve(let to, let first, let second): return ["C", to.x, to.y, first.x, first.y, second.x, second.y]
                    case .close: return ["Z"]
                    }
                },
            ] as [String: Any]
        }
        if let paragraphs = shape.formattedParagraphs {
            output["paras"] = paragraphs.map { paragraph -> [String: Any] in
                var described: [String: Any] = [
                    "sb": paragraph.spaceBefore, "sa": paragraph.spaceAfter,
                    "runs": paragraph.runs.map { run -> [String: Any] in
                        var described: [String: Any] = ["t": run.style.allCaps == true ? run.text.uppercased() : run.text]
                        if run.style.isBold == true { described["b"] = true }
                        if run.style.isItalic == true { described["i"] = true }
                        if run.style.underline == true { described["u"] = true }
                        if run.style.isStruckThrough == true { described["x"] = true }
                        if let font = run.style.fontName { described["f"] = font }
                        if let size = run.style.fontSize { described["z"] = Double(size) / 2 }
                        if let color = run.style.colorHex { described["c"] = color }
                        return described
                    },
                ]
                if let alignment = paragraph.alignment { described["al"] = alignment.rawValue }
                if let multiple = paragraph.lineHeightMultiple { described["lh"] = multiple }
                return described
            }
        }
        return output
    }

    private mutating func table(_ table: Table, available: Double? = nil) -> [String: Any] {
        let appearances = TableStyling.resolvedAppearances(of: table, styles: document.styles)
        let hasBorders = table.hasBorders || document.styles.tableHasBorders(styleID: table.styleID)
        var output: [String: Any] = [
            "k": "t", "id": table.id.uuidString,
            "w": table.layoutWidths(available: available ?? pictureSetup.contentWidth),
            "autoFit": table.autoFit,
            "b": hasBorders,
        ]
        if let color = table.borderColorHex ?? document.styles.tableBorderColor(styleID: table.styleID) {
            output["bc"] = colors(color, isText: false)
        }
        if let position = table.position {
            let gaps = position.distances
            var anchor: [String: Any] = [
                "horizontal": position.horizontal, "vertical": position.vertical, "x": position.x, "y": position.y,
                "gaps": [gaps.top, gaps.bottom, gaps.left, gaps.right], "overlap": position.allowsOverlap,
            ]
            if position.rotation != 0 { anchor["rotation"] = position.rotation }
            if let x = position.xSpec { anchor["xSpec"] = x }
            if let y = position.ySpec { anchor["ySpec"] = y }
            output["position"] = anchor
        }
        if table.rightToLeft { output["rtl"] = true }
        if table.alignment == nil, let indent = points(table.indent), indent > 0 { output["in"] = indent }
        switch table.visualAlignment {
        case .center: output["a"] = "center"
        case .trailing: output["a"] = "right"
        default: break
        }
        let merges = Dictionary(uniqueKeysWithValues: table.verticalMerges.map { merge in
            (CellPosition(row: merge[0].row, column: merge[0].cell), merge)
        })
        let (counts, groups) = table.paginationRowCounts(styles: document.styles)
        output["rows"] = table.rows.enumerated().map { rowIndex, row -> [String: Any] in
            var rowOutput: [String: Any] = ["id": row.id.uuidString]
            if row.cannotSplit { rowOutput["cantSplit"] = true }
            if row.isHeader { rowOutput["hd"] = true }
            if counts[rowIndex] > 1 { rowOutput["keepRows"] = counts[rowIndex] }
            if groups[rowIndex] > counts[rowIndex] { rowOutput["keepGroup"] = groups[rowIndex] }
            if row.spacing(in: table) > 0 { rowOutput["gap"] = row.spacing(in: table) }
            if let height = points(row.height) { rowOutput[row.isHeightExact ? "hx" : "h"] = height }
            rowOutput["c"] = row.cells.enumerated().map { cellIndex, cell -> [String: Any] in
                var appearance = appearances[rowIndex][cellIndex]
                let merge = merges[CellPosition(row: rowIndex, column: cellIndex)]
                if let end = merge?.last {
                    appearance.borders[.bottom] = appearances[end.row][end.cell].borders[.bottom]
                }
                var cellOutput: [String: Any] = [
                    "id": cell.id.uuidString,
                    "b": cell.blocks.indices.map { self.block(cell.blocks, at: $0, cell: appearance) },
                ]
                let margins = appearance.margins
                cellOutput["pad"] = [margins.top, margins.right, margins.bottom, margins.left]
                if cell.fitText { cellOutput["fit"] = true }
                if cell.noWrap { cellOutput["nowrap"] = true }
                if cell.textDirection != .horizontal { cellOutput["dir"] = cell.textDirection.rawValue }
                cellOutput["va"] = appearance.verticalAlignment.rawValue
                var edges: [String: Any] = [:]
                for (key, side) in [("t", TableBorders.Side.top), ("r", .right), ("b", .bottom), ("l", .left)] {
                    guard let line = appearance.borders[side] else { continue }
                    let style = line.style.lowercased()
                    edges[key] = [
                        "w": max(0.5, Double(line.size) / 8), "c": colors(line.colorHex ?? "000000", isText: true),
                        "s": style == "double" ? "double" : style.contains("dash") ? "dashed" : style.contains("dot") ? "dotted" : "solid",
                    ]
                }
                cellOutput["bd"] = edges
                if cell.gridSpan > 1 { cellOutput["span"] = cell.gridSpan }
                switch cell.verticalMerge {
                case .restart:
                    cellOutput["vm"] = "r"
                    cellOutput["rowSpan"] = merge?.count
                case .continue: cellOutput["vm"] = "c"
                case nil: break
                }
                if let pattern = appearance.shadingPattern { cellOutput["pattern"] = shading(pattern) }
                if let fill = appearance.fillHex { cellOutput["bg"] = colors(fill, isText: false) }
                return cellOutput
            }
            return rowOutput
        }
        return output
    }

    // MARK: - Looks

    /// Points, from twentieths of a point.
    private func points(_ twips: Int?) -> Double? {
        twips.map { Double($0) / 20 }
    }

    private func paragraphLook(direct: ParagraphProperties, resolved: ParagraphProperties, isListItem: Bool) -> [String: Any] {
        var look: [String: Any] = [:]
        if let strict = resolved.kinsoku { look["strict"] = strict }
        if let latin = resolved.spaceLatin { look["spaceLatin"] = latin }
        if let digits = resolved.spaceDigits { look["spaceDigits"] = digits }
        let rtl = resolved.rightToLeft == true
        if rtl { look["rtl"] = true }
        switch resolved.alignment ?? .leading {
        case .leading: if rtl { look["a"] = "right" }
        case .center: look["a"] = "center"
        case .trailing: look["a"] = rtl ? "left" : "right"
        case .justified: look["a"] = "justify"
        }
        // A list level's indentation sits between the style's and the paragraph's own.
        let level = ListCounter.listReference(resolved).flatMap { document.numbering.level($0.level, of: $0.numberingID) }
        let left = direct.indentLeft ?? level?.indentLeft ?? resolved.indentLeft ?? 0
        let firstLine = direct.indentFirstLine ?? level.flatMap { $0.hanging.map { -$0 } ?? $0.firstLine } ?? resolved.indentFirstLine ?? 0
        if left != 0 { look[rtl ? "ir" : "il"] = Double(max(0, left)) / 20 }
        if let right = resolved.indentRight, right != 0 { look[rtl ? "il" : "ir"] = Double(max(0, right)) / 20 }
        if firstLine != 0 { look["fi"] = Double(firstLine) / 20 }
        if isListItem {
            look["li"] = true
            if let level {
                look["labelAlign"] = level.alignment.rawValue
                look["suffix"] = level.suffix.rawValue
                look["tabInterval"] = max(1, Double(document.defaultTabStop) / 20)
            }
        }
        if document.styles.autoHyphenation && resolved.suppressAutoHyphens != true {
            look["hyphens"] = true
            if let zone = document.styles.hyphenationZone { look["hz"] = Double(zone) / 20 }
            if let limit = document.styles.consecutiveHyphenLimit, limit > 0 { look["hl"] = limit }
            if document.styles.doNotHyphenateCaps { look["noCaps"] = true }
        }
        look["sb"] = points(resolved.spacingBefore) ?? 0
        look["sa"] = points(resolved.spacingAfter) ?? 0
        if let pitch = document.pageSetup.linePitch, pitch > 0, resolved.snapsToGrid != false, resolved.lineSpacing?.rule != .exact {
            let style = document.styles.resolvedRunStyle(RunStyle(), paragraphStyleID: direct.styleID ?? document.styles.defaultParagraphStyleID)
            let step = Double(pitch) / 20
            let natural = Double(style.fontSize ?? 22) * 0.575
            let height = max(1, ceil((natural - 0.5) / step)) * step
            if let spacing = resolved.lineSpacing {
                look["le"] = spacing.rule == .auto ? height * max(1, Double(spacing.line) / 240) : max(height, Double(spacing.line) / 20)
            } else {
                look["le"] = height
            }
        } else if let spacing = resolved.lineSpacing {
            switch spacing.rule {
            case .auto: look["lm"] = Double(spacing.line) / 240
            case .exact: look["le"] = Double(spacing.line) / 20
            case .atLeast: look["ll"] = Double(spacing.line) / 20
            }
        }
        if let pattern = resolved.shadingPattern { look["pattern"] = shading(pattern) }
        if let shading = resolved.shadingHex { look["bg"] = colors(shading, isText: false) }
        if let borders = resolved.borders, !borders.isEmpty {
            var edges: [String: Any] = [:]
            for (key, line) in [("t", borders.top), ("l", borders.left), ("b", borders.bottom), ("r", borders.right)] {
                guard let line, line.style != "none", line.style != "nil" else { continue }
                edges[key] = [
                    "w": max(0.5, Double(line.size) / 8), "s": line.style == "double" ? "double"
                        : line.style.contains("dash") ? "dashed" : line.style.contains("dot") ? "dotted" : "solid",
                    "c": colors(line.colorHex ?? "000000", isText: true), "p": Double(line.space),
                ]
            }
            if !edges.isEmpty { look["bd"] = edges }
        }
        if let stops = resolved.tabStops?.filter({ $0.alignment != .clear && $0.alignment != .bar }), !stops.isEmpty {
            look["tabs"] = stops.map { ["p": Double($0.position) / 20, "a": $0.alignment.rawValue] }
        }
        if let dropCap = resolved.dropCap { look["dc"] = dropCap.lines }
        return look
    }

    /// The index of a run look in the shared table.
    private mutating func runStyle(
        _ direct: RunStyle, paragraphStyleID: String?, styles: StyleSheet, hyperlink: Hyperlink? = nil, background: String?
    ) -> Int {
        var style = styles.resolvedRunStyle(direct, paragraphStyleID: paragraphStyleID ?? styles.defaultParagraphStyleID)
        if hyperlink != nil, style.colorHex == nil {
            // A link the document gave no colour of its own still reads as one.
            style.colorHex = "0563C1"
            style.underline = style.underline ?? true
        }
        var look: [String: Any] = [:]
        if let family = fontFamily(style.fontName, eastAsian: style.eastAsianFontName, styles: styles) { look["f"] = family }
        look["z"] = Double(style.fontSize ?? 22) / 2
        if style.isBold == true { look["b"] = true }
        if style.isItalic == true { look["i"] = true }
        if style.underline == true { look["u"] = style.underlineStyle ?? "single" }
        if style.underline == true, let color = style.underlineColorHex { look["uc"] = textColors(color, on: background) }
        if style.isDoubleStruckThrough == true {
            look["x"] = 2
        } else if style.isStruckThrough == true {
            look["x"] = 1
        }
        let highlight = style.highlight.flatMap { RunStyle.highlightColors[$0] }
        if let highlight { look["hl"] = colors(highlight, isText: false) }
        if highlight == nil, let shading = style.shadingHex { look["sd"] = colors(shading, isText: false) }
        let behind = highlight ?? style.shadingHex ?? background
        if let text = style.colorHex ?? (behind != nil ? "000000" : nil) {
            look["c"] = textColors(text, on: behind)
        }
        switch style.verticalAlignment {
        case .superscript: look["v"] = "super"
        case .subscript: look["v"] = "sub"
        default: break
        }
        if let position = style.position, position != 0 { look["pos"] = Double(position) / 2 }
        if style.allCaps == true { look["caps"] = true }
        if style.smallCaps == true { look["sc"] = true }
        if let scale = style.characterScale, scale != 100 { look["scaleX"] = Double(scale) / 100 }
        if let fit = style.fitText {
            look["fitWidth"] = Double(fit.width) / 20
            look["fitId"] = fit.id
        }
        if let line = style.characterBorder, line.style != "none" {
            let kind = line.style.lowercased()
            look["border"] = [
                "w": max(0.5, Double(line.size) / 8), "p": line.space, "c": colors(line.colorHex ?? "000000", isText: true),
                "s": kind == "double" ? "double" : kind.contains("dash") ? "dashed" : kind.contains("dot") ? "dotted" : "solid",
            ] as [String: Any]
        }
        if !style.fontFeatures.isEmpty { look["features"] = style.fontFeatures }
        if let threshold = style.kerningThreshold { look["kern"] = (style.fontSize ?? 22) >= threshold }
        if let emphasis = style.emphasis { look["em"] = emphasis }
        if let spacing = style.characterSpacing, spacing != 0 { look["ls"] = Double(spacing) / 20 }
        if let stroke = style.textStroke {
            var edge: [String: Any] = ["c": stroke.colorHex, "a": stroke.alpha, "w": stroke.width]
            if let gradient = stroke.gradient { edge["grad"] = Self.describe(gradient) }
            look["stroke"] = edge
        } else if style.outline == true { look["o"] = true }
        if let alpha = style.fillAlpha, alpha < 1 { look["inkAlpha"] = alpha }
        if let gradient = style.textGradient { look["grad"] = Self.describe(gradient) }
        if let mirror = style.reflection, mirror.startAlpha > 0 || mirror.endAlpha > 0 {
            look["reflection"] = [
                "start": mirror.start, "end": mirror.end, "a": mirror.startAlpha, "b": mirror.endAlpha,
                "angle": mirror.fadeAngle, "x": mirror.x, "y": mirror.y, "blur": mirror.blur,
                "sx": mirror.scaleX, "sy": mirror.scaleY, "kx": mirror.skewX, "ky": mirror.skewY,
                "ax": mirror.anchorX, "ay": mirror.anchorY,
            ]
        }
        if let shadow = style.textShadow {
            look["shadow"] = ["x": shadow.offset.x, "y": shadow.offset.y, "b": shadow.blur / 2,
                              "c": shadow.colorHex, "a": shadow.alpha] as [String: Any]
        } else if style.shadow == true { look["sh"] = true }
        if let glow = style.textGlow, glow.radius > 0 {
            look["glow"] = ["x": 0, "y": 0, "b": glow.radius, "c": glow.colorHex, "a": glow.alpha] as [String: Any]
        }
        if style.emboss == true || style.imprint == true { look["em"] = style.emboss == true ? "emboss" : "imprint" }

        let key = Self.key(look)
        if let index = runStyleIndex[key] { return index }
        runStyles.append(look)
        runStyleIndex[key] = runStyles.count - 1
        return runStyles.count - 1
    }

    private static func key(_ look: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: look, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Fonts Word documents name that are seldom installed, and ones like them that often are.
    private static let substitutes: [String: [String]] = [
        "Calibri": ["Carlito"], "Cambria": ["Caladea", "Georgia"], "Constantia": ["Georgia"],
        "Book Antiqua": ["Palatino", "Palatino Linotype"], "Garamond": ["EB Garamond", "Baskerville"],
        "Century": ["Georgia"], "Consolas": ["Menlo", "Monaco"], "Lucida Console": ["Menlo", "Monaco"],
        "Times": ["Times New Roman", "Liberation Serif"], "Arial CYR": ["Arial", "Liberation Sans"],
        "Times New Roman": ["Times", "Liberation Serif"], "Arial": ["Helvetica", "Liberation Sans"],
        "Courier New": ["Courier", "Liberation Mono"],
        "MS Mincho": ["Hiragino Mincho ProN", "Yu Mincho"], "ＭＳ 明朝": ["Hiragino Mincho ProN", "Yu Mincho"],
        "Yu Mincho": ["Hiragino Mincho ProN"], "游明朝": ["Hiragino Mincho ProN"],
        "MS Gothic": ["Hiragino Sans", "Yu Gothic"], "ＭＳ ゴシック": ["Hiragino Sans", "Yu Gothic"],
        "Yu Gothic": ["Hiragino Sans"], "游ゴシック": ["Hiragino Sans"], "Meiryo": ["Hiragino Sans"],
        "メイリオ": ["Hiragino Sans"], "SimSun": ["PingFang SC"], "宋体": ["PingFang SC"],
        "Microsoft YaHei": ["PingFang SC"], "PMingLiU": ["PingFang TC"], "Microsoft JhengHei": ["PingFang TC"],
        "Malgun Gothic": ["Apple SD Gothic Neo"], "Batang": ["Apple SD Gothic Neo"], "맑은 고딕": ["Apple SD Gothic Neo"],
    ]

    private static let monospaced: Set = ["Consolas", "Courier New", "Courier", "Menlo", "Monaco", "Lucida Console", "SF Mono"]
    private static let serif: Set = [
        "Times New Roman", "Times", "Georgia", "Cambria", "Constantia", "Garamond", "Book Antiqua", "Palatino",
        "Baskerville", "Century", "Hoefler Text", "MS Mincho", "ＭＳ 明朝", "Yu Mincho", "游明朝", "SimSun", "宋体",
        "PMingLiU", "Batang", "Hiragino Mincho ProN",
    ]

    /// A CSS font stack for a family: the family, what stands in for it, then a
    /// generic family like it. `nil` for the system font, as the Apple apps
    /// set text with no font of its own.
    private func fontFamily(_ name: String?, eastAsian: String? = nil, styles: StyleSheet) -> String? {
        var family = name
        if family == RunStyle.minorThemeFont { family = styles.minorFont }
        if family == RunStyle.majorThemeFont { family = styles.majorFont }
        guard let family, !family.isEmpty else { return nil }
        // East Asian text falls through the Latin font to the one named for it.
        var other = eastAsian
        if other == RunStyle.minorThemeFont { other = styles.minorEastAsianFont }
        if other == RunStyle.majorThemeFont { other = styles.majorEastAsianFont }
        let families = [family] + (other.map { $0.isEmpty || $0 == family ? [] : [$0] } ?? [])
        let fallback = styles.fonts[family]?.fallback
        let generic = Self.monospaced.contains(family) || fallback == "Courier New" ? "monospace"
            : Self.serif.contains(family) || fallback == "Times New Roman" ? "serif" : "system-ui, sans-serif"
        var names: [String] = []
        for requested in families {
            let info = styles.fonts[requested]
            let preferred = [requested, info?.alternate].compactMap { $0 }.filter { !$0.isEmpty }
            names += preferred
            names += preferred.flatMap { Self.substitutes[$0] ?? [] }
            if let family = info?.fallback, Self.substitutes[requested] == nil {
                names.append(family)
                names += Self.substitutes[family] ?? []
            }
        }
        var seen: Set<String> = []
        let stack = names.filter { seen.insert($0).inserted }
            .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
        return (stack + [generic]).joined(separator: ", ")
    }

    /// A colour as `#RRGGBB` in light appearance, and as adapted for dark.
    private func shading(_ pattern: ShapePattern) -> [String: Any] {
        ["cells": pattern.cells, "fg": colors(pattern.foregroundHex, isText: true), "bg": colors(pattern.backgroundHex, isText: false)]
    }

    private func colors(_ hex: String, isText: Bool) -> [String] {
        let light = Self.css(hex)
        let dark = AdaptiveColor.resolve(hex: hex, for: .dark, isText: isText)?.argbHex.map(Self.css) ?? light
        return [light, dark]
    }

    private func textColors(_ hex: String, on background: String?) -> [String] {
        let light = Self.css(hex)
        let dark = AdaptiveColor.resolveText(hex: hex, on: background, for: .dark)?.argbHex.map(Self.css) ?? light
        return [light, dark]
    }

    /// `#RRGGBB` from OOXML's `RRGGBB` or `AARRGGBB`.
    private static func css(_ hex: String) -> String {
        "#" + String(hex.trimmingCharacters(in: .whitespaces).suffix(6)).lowercased()
    }

    // MARK: - Sections

    /// Each section's page size, margins, columns, and headers and footers, in order.
    private mutating func sections() -> [[String: Any]] {
        let setups = document.body.compactMap { block -> PageSetup? in
            if case .paragraph(let paragraph) = block { return paragraph.section }
            return nil
        } + [document.pageSetup]
        let layout = WordDocumentHeaderFooter(document: document, sections: setups)
        return zip(setups, layout.sections).map { setup, section in
            var output: [String: Any] = [
                "w": Double(setup.width) / 20, "h": Double(setup.height) / 20,
                "mt": Double(setup.layoutMargins.top) / 20, "mb": Double(setup.marginBottom) / 20,
                "ml": Double(setup.layoutMargins.left) / 20, "mr": Double(setup.layoutMargins.right) / 20,
                "hd": Double(section.headerDistance), "fd": Double(section.footerDistance),
                "start": setup.start.rawValue, "cols": setup.columns,
                "title": section.titlePage,
            ]
            for kind in NoteKind.allCases {
                output[kind.rawValue + "Position"] = setup.noteSettings[kind]?.position ?? document.noteSettings[kind]?.position
            }
            if let format = section.pageNumberFormat { output["nf"] = format }
            if let start = section.pageNumberStart { output["ns"] = start }
            if let chapters = section.chapterNumbering { output["nc"] = ["l": chapters.headingLevel, "s": chapters.separator] }
            if setup.textDirection.isVertical { output["td"] = setup.textDirection.rawValue }
            if setup.verticalAlignment != .top { output["va"] = setup.verticalAlignment.rawValue }
            if setup.rightToLeft { output["rtl"] = true }
            if setup.hasColumns {
                let frames = setup.columnFrames(width: setup.contentWidth)
                output["columns"] = frames.map { ["x": $0.x, "w": $0.width] }
            }
            if setup.mirrorMargins { output["mirror"] = true }
            if let lines = setup.lineNumbering {
                output["ln"] = ["by": lines.countBy, "start": lines.start, "restart": lines.restart.rawValue, "distance": lines.distance]
            }
            if let borders = section.pageBorders {
                var sides: [String: Any] = [:]
                for (side, key) in [(PageBorders.Side.top, "t"), (.left, "l"), (.bottom, "b"), (.right, "r")] {
                    guard let line = borders.lines[side] else { continue }
                    sides[key] = [
                        "st": line.style, "w": line.width, "sp": line.space,
                        "c": colors(line.colorHex ?? "000000", isText: true),
                    ]
                }
                output["pb"] = ["fp": borders.fromPageEdge, "d": borders.display.rawValue, "s": sides]
            }
            func texts(_ parts: [HeaderFooterKind: HeaderFooterText]) -> [String: Any] {
                parts.reduce(into: [:]) { result, entry in
                    let margin = entry.value
                    let text = margin.isEdited ? margin.text : margin.runningTemplate ?? margin.text
                    guard !margin.isBlank else { return }
                    let references = margin.styleReferences.map { reference -> [String: Any] in
                        let name = reference.style.lowercased()
                        let style = document.styles.styles.values.first { $0.name.lowercased() == name }?.id ?? reference.style
                        return ["token": reference.token, "style": style, "last": reference.last]
                    }
                    var part: [String: Any] = ["t": text, "a": margin.alignment.rawValue, "refs": margin.isEdited ? [] : references]
                    let width = (Double(setup.width) - setup.layoutMargins.left - setup.layoutMargins.right) / 20
                    let blocks = HeaderFooterReader.template(margin, document: document, width: width)
                    let bodyCount = self.references.count
                    pictureSetup = setup
                    marginPath = margin.partPath
                    counter = ListCounter(styles: document.styles, numbering: document.numbering)
                    part["blocks"] = blocks.indices.map { self.block(blocks, at: $0) }
                    self.references.removeLast(self.references.count - bodyCount)
                    marginPath = nil
                    if let mark = margin.watermark {
                        part["watermark"] = ["text": mark.text, "font": mark.fontName ?? "", "color": mark.colorHex,
                                             "opacity": mark.opacity, "rot": mark.rotation, "w": mark.width, "h": mark.height] as [String: Any]
                    }
                    result[entry.key.rawValue] = part
                }
            }
            output["head"] = texts(section.headers)
            output["foot"] = texts(section.footers)
            return output
        }
    }

    /// The document's default look, for text typed where there is none.
    private mutating func defaults() -> [String: Any] {
        let styles = document.styles
        let resolved = styles.resolvedParagraphProperties(ParagraphProperties())
        return [
            "s": paragraphLook(direct: ParagraphProperties(), resolved: resolved, isListItem: false),
            "r": runStyle(RunStyle(), paragraphStyleID: nil, styles: styles, background: nil),
        ]
    }
}
