#if canImport(UIKit) || canImport(AppKit)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The editor's text for a run of blocks, and what does not fit in it.
public struct RenderedText {
    public let string: NSMutableAttributedString
    /// The last paragraph, which has no mark of its own to carry its box when
    /// it is empty.
    public let finalParagraph: Paragraph
    /// Markers after the last character of the last paragraph.
    public let trailingMarkers: [Inline]

    public init(string: NSMutableAttributedString, finalParagraph: Paragraph, trailingMarkers: [Inline]) {
        self.string = string
        self.finalParagraph = finalParagraph
        self.trailingMarkers = trailingMarkers
    }
}

/// Turns blocks into the attributed text the page view edits and the PDF
/// export draws.
///
/// Paragraphs become their text, each ended by a paragraph mark except the
/// last. Tables become one picture per row, so a long table breaks across
/// pages between rows, and kept blocks one picture per line of what they hold.
public enum DocumentRenderer: Sendable {
    /// `finalSection`, the document's last section, narrows tables and
    /// pictures in sections set in columns to their columns.
    public static func render(_ blocks: [Block], context baseContext: RenderContext, finalSection: PageSetup? = nil) -> RenderedText {
        let output = NSMutableAttributedString()
        var labeler = ListLabeler(context: baseContext)
        var finalParagraph = Paragraph()
        var trailing: [Inline] = []
        var sections = blocks.compactMap { block -> PageSetup? in
            guard finalSection != nil, case .paragraph(let paragraph) = block else { return nil }
            return paragraph.section
        }.makeIterator()
        var context = baseContext
        func setSection(_ setup: PageSetup?) {
            guard let setup else { return }
            context.pageSetup = setup
            context.linePitch = setup.linePitch.map { CGFloat($0) / 20 }
            context.contentWidth = baseContext.contentWidth
            if setup.hasColumns, let width = setup.columnFrames(width: setup.contentWidth).map(\.width).min() {
                context.contentWidth = min(context.contentWidth, width)
            }
        }
        setSection(sections.next() ?? finalSection)

        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            switch block {
            case .paragraph(let paragraph):
                let label = labeler.label(for: paragraph.properties)
                let (text, leftover) = render(paragraph, label: label, context: context, withMark: !isLast)
                output.append(text)
                if paragraph.section != nil { setSection(sections.next() ?? finalSection) }
                if isLast {
                    finalParagraph = paragraph
                    trailing = leftover
                }
            case .table, .preserved:
                output.append(renderBlock(block, context: context, onPage: finalSection != nil))
                // A block is followed by a paragraph, which Word insists on.
                if isLast { finalParagraph = Paragraph() }
            }
        }
        respace(output, around: NSRange(location: 0, length: output.length), finalParagraph: finalParagraph, styles: baseContext.styles)
        return RenderedText(string: output, finalParagraph: finalParagraph, trailingMarkers: trailing)
    }

    // MARK: - Paragraphs

    public static func paragraphAttributes(
        _ paragraph: Paragraph, label: ListLabelBox?, context: RenderContext
    ) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .librettoParagraph: ParagraphBox(paragraph),
            .paragraphStyle: paragraphStyle(paragraph, context: context, label: label),
        ]
        if let label { attributes[.librettoListLabel] = label }
        if let dropCap = context.styles.resolvedParagraphProperties(paragraph.properties).dropCap {
            attributes[.librettoDropCap] = DropCapBox(dropCap)
        }
        return attributes
    }

    static func paragraphStyle(_ paragraph: Paragraph, context: RenderContext, label: ListLabelBox?) -> NSParagraphStyle {
        var style = Typography.paragraphStyle(paragraph.properties, context: context, isListItem: label != nil)
        if let start = label?.textStart, let adjusted = style.mutableCopy() as? NSMutableParagraphStyle {
            adjusted.firstLineHeadIndent = max(0, start)
            style = adjusted
        }
        var reach: CGFloat = 0
        for inline in paragraph.inlines {
            let run = context.styles.resolvedRunStyle(inline.format.style, paragraphStyleID: paragraph.properties.styleID)
            if let line = run.characterBorder, line.style != "none", run.isHidden != true {
                reach = max(reach, CGFloat(line.space) + CGFloat(line.size) / 8 * (line.style == "double" ? 3 : 1))
            }
        }
        if reach > 0, let adjusted = style.mutableCopy() as? NSMutableParagraphStyle {
            adjusted.lineSpacing = max(adjusted.lineSpacing, 2 * reach + 1)
            adjusted.paragraphSpacingBefore = max(adjusted.paragraphSpacingBefore, reach)
            adjusted.paragraphSpacing = max(adjusted.paragraphSpacing, reach)
            style = adjusted
        }
        let defaults = context.styles.mathDefaults.resolving(context.styles.resolvedParagraphProperties(paragraph.properties))
        guard let alignment = MathRenderer.displayAlignment(of: paragraph.inlines.compactMap {
            if case .paragraphChild(let xml, _) = $0.content { return xml }
            return nil
        }, defaults: defaults), let adjusted = style.mutableCopy() as? NSMutableParagraphStyle else { return style }
        adjusted.alignment = alignment
        return adjusted
    }

    /// One paragraph's text. Returns markers that found no character to ride
    /// on, which happens only when there is no mark.
    public static func render(
        _ paragraph: Paragraph, label: ListLabelBox?, context: RenderContext, withMark: Bool
    ) -> (NSAttributedString, [Inline]) {
        let output = NSMutableAttributedString()
        let base = paragraphAttributes(paragraph, label: label, context: context)
        var pending: [Inline] = []
        var lastFormat = RunFormat()

        func append(_ piece: NSMutableAttributedString) {
            if !pending.isEmpty {
                // The whole first character, which may be more than one UTF-16 unit.
                let first = (piece.string as NSString).rangeOfComposedCharacterSequence(at: 0)
                piece.addAttribute(.librettoMarkers, value: MarkersBox(pending), range: first)
                pending = []
            }
            output.append(piece)
        }

        func styled(_ string: String, _ format: RunFormat, _ attributes: [NSAttributedString.Key: Any]) -> NSMutableAttributedString {
            let piece = NSMutableAttributedString(string: string, attributes: attributes)
            guard !string.utf8.allSatisfy({ $0 < 128 }) else { return piece }
            let styleID = paragraph.properties.styleID ?? context.styles.defaultParagraphStyleID
            let style = context.styles.resolvedRunStyle(format.style, paragraphStyleID: styleID)
            guard style.isHidden != true || context.showsHiddenText else { return piece }
            var fonts: [FontScripts.Face: PlatformFont] = [:]
            var offset = 0
            for part in FontScripts.runs(string, style: style, styles: context.styles) {
                let range = NSRange(location: offset, length: part.text.utf16.count)
                offset += range.length
                let face = part.face
                if fonts[face] == nil {
                    fonts[face] = Typography.font(for: face.applying(to: style), styles: context.styles)
                }
                if let font = fonts[face] { piece.addAttribute(.font, value: font, range: range) }
            }
            return piece
        }

        for inline in paragraph.inlines {
            if inline.content.isMarker {
                pending.append(inline)
                continue
            }
            var attributes = base.merging(
                runAttributes(
                    inline.format, hyperlink: inline.hyperlink, revision: inline.revision, paragraph: paragraph,
                    context: context
                )
            ) { _, run in run }
            let string: String
            switch inline.content {
            case .text(let text):
                string = text.replacingOccurrences(of: "\n", with: TextCharacters.lineBreak)
            case .tab:
                string = "\t"
            case .lineBreak:
                string = TextCharacters.lineBreak
            case .pageBreak:
                string = TextCharacters.pageBreak
            case .columnBreak:
                string = TextCharacters.columnBreak
            case .image(let image):
                attributes[.attachment] = imageAttachment(
                    image, inline: inline, context: context,
                    maximumHeight: maximumImageHeight(in: base[.paragraphStyle] as? NSParagraphStyle, context: context),
                    font: attributes[.font] as? PlatformFont
                )
                string = TextCharacters.attachment
            case .paragraphChild where inline.displayImage != nil:
                if let image = inline.displayImage {
                    attributes[.attachment] = imageAttachment(image, inline: inline, context: context)
                }
                attributes[.librettoToken] = InlineBox(inline, display: TextCharacters.attachment)
                string = TextCharacters.attachment
            case .paragraphChild(let xml, _) where MathRenderer.isEquation(xml):
                // An equation stands in its line as its picture, sitting on the baseline.
                attributes[.attachment] = equationAttachment(xml, attributes: attributes, context: context, paragraph: paragraph.properties)
                attributes[.librettoToken] = InlineBox(inline, display: TextCharacters.attachment)
                string = TextCharacters.attachment
            case .paragraphChild(_, let display) where inline.combinedBrackets != nil || inline.rotatedCompression != nil:
                if let image = groupedAttachment(inline, paragraph: paragraph, context: context) {
                    attributes[.attachment] = image
                    string = TextCharacters.attachment
                } else {
                    string = display ?? ""
                }
                attributes[.librettoToken] = InlineBox(inline, display: string)
            case .runChild(_, let display) where inline.ruby != nil:
                if let ruby = inline.ruby, let display,
                   let image = rubyAttachment(display, ruby: ruby, paragraph: paragraph, context: context) {
                    attributes[.attachment] = image
                    string = TextCharacters.attachment
                } else {
                    string = display ?? ""
                }
                attributes[.librettoToken] = InlineBox(inline, display: string)
            case .runChild(_, let display), .paragraphChild(_, let display):
                let shown = display ?? ""
                let box = InlineBox(inline, display: shown)
                attributes[.librettoToken] = box
                string = shown
                if inline.displayRuns != nil, !shown.isEmpty {
                    // Each run it holds in its own formatting, all one element: the box they share.
                    let piece = NSMutableAttributedString()
                    let pieces = inline.displayPieces(shown)
                    for run in pieces {
                        var look = base.merging(
                            runAttributes(
                                run.format, hyperlink: inline.hyperlink, revision: inline.revision,
                                paragraph: paragraph, context: context
                            )
                        ) { _, run in run }
                        look[.librettoToken] = box
                        piece.append(styled(run.text, run.format, look))
                    }
                    append(piece)
                    lastFormat = pieces.last?.format ?? inline.format
                    continue
                }
            case .note(let reference):
                let shown = context.noteNumbers["\(reference.kind.rawValue):\(reference.id)"] ?? "*"
                attributes[.librettoToken] = InlineBox(inline, display: shown)
                string = shown
            }
            guard !string.isEmpty else { continue }
            append(styled(string, inline.format, attributes))
            lastFormat = inline.format
        }

        finishSpacing(output, in: NSRange(location: 0, length: output.length), paragraph: paragraph, context: context)
        guard withMark else { return (output, pending) }
        // The mark looks like the text before it, so an empty paragraph is as
        // tall as one with text in it.
        var attributes = base.merging(
            runAttributes(lastFormat, hyperlink: nil, revision: paragraph.markRevision, paragraph: paragraph, context: context)
        ) { _, run in run }
        // A highlight or shading stops at the text; on the mark it would run on to the margin.
        attributes[.backgroundColor] = nil
        attributes[.librettoEmphasis] = nil
        attributes[.librettoCharacterBorder] = nil
        attributes[.librettoFitText] = nil
        attributes[.librettoReflection] = nil
        attributes[.librettoGradient] = nil
        attributes[.librettoStrokeGradient] = nil
        if !pending.isEmpty { attributes[.librettoMarkers] = MarkersBox(pending) }
        output.append(NSAttributedString(string: "\n", attributes: attributes))
        return (output, [])
    }

    public static func runAttributes(
        _ format: RunFormat, hyperlink: Hyperlink?, revision: Revision? = nil, paragraph: Paragraph,
        context: RenderContext
    ) -> [NSAttributedString.Key: Any] {
        var attributes = Typography.runAttributes(
            format.style, paragraph: paragraph.properties, hyperlink: hyperlink, revision: revision, context: context
        )
        attributes[.librettoRun] = RunBox(format, hyperlink: hyperlink, revision: revision)
        return attributes
    }

    /// How tall a picture can be and still have its line fit on a page:
    /// the line is taller than the picture by the paragraph's spacing, and
    /// stretched by its line height.
    public static func maximumImageHeight(in style: NSParagraphStyle?, context: RenderContext) -> CGFloat {
        let spacing = (style?.paragraphSpacingBefore ?? 0) + (style?.paragraphSpacing ?? 0)
        let multiple = max(1, style?.lineHeightMultiple ?? 1)
        return max(24, (context.contentHeight - spacing) / multiple * 0.9)
    }

    public static func imageAttachment(
        _ image: InlineImage, inline: Inline, context: RenderContext, maximumHeight: CGFloat? = nil,
        font: PlatformFont? = nil
    ) -> ImageAttachment {
        let attachment = ImageAttachment()
        attachment.inline = inline
        attachment.image = context.images.image(for: image, in: context.package, scheme: context.scheme) ?? PlatformImage.symbol("photo")
        #if canImport(UIKit)
        attachment.accessibilityLabel = image.accessibleDescription
        attachment.accessibilityElementsHidden = image.isDecorative
        #else
        if let copy = attachment.image?.copy() as? NSImage {
            copy.accessibilityDescription = image.accessibleDescription
            attachment.image = copy
        }
        #endif
        // A floating picture takes no room in its line: the page layout sets it where it sits. It is
        // as tall as the text around it, so a paragraph holding nothing else keeps a line, as in Word.
        guard image.wrap == .inline else {
            // Its ascent and descent rounded, as the text's line rounds them.
            attachment.bounds = font.map { font in
                let descent = (-font.descender).rounded()
                return CGRect(x: 0, y: -descent, width: 0.01, height: font.ascender.rounded() + descent)
            }
                ?? CGRect(x: 0, y: 0, width: 0.01, height: 0.01)
            return attachment
        }
        // Never wider than the text, nor taller than a page, or it could not be laid out at all. An object
        // drawn past its frame, turned or with effects, takes that room in its line too, as in Word.
        let past = image.object.map { ObjectRenderer.overhang(for: $0, size: CGSize(width: image.width, height: image.height)) }
            ?? ObjectRenderer.pictureOverhang(image)
        let width = image.width + past.left + past.right
        let height = image.height + past.top + past.bottom
        let tallest = maximumHeight ?? context.contentHeight * 0.75
        let scale = min(1, context.contentWidth / max(width, 1), tallest / max(height, 1))
        attachment.bounds = CGRect(x: 0, y: 0, width: width * scale, height: height * scale)
        return attachment
    }

    private static func groupedAttachment(_ inline: Inline, paragraph: Paragraph, context: RenderContext) -> NSTextAttachment? {
        func attributes(_ format: RunFormat, scale: CGFloat) -> [NSAttributedString.Key: Any] {
            Typography.runAttributes(format.style, paragraph: paragraph.properties, hyperlink: inline.hyperlink,
                                     revision: inline.revision, context: context, fontScale: scale)
        }
        let full = attributes(inline.format, scale: 1)
        let font = full[.font] as? PlatformFont
        if let compress = inline.rotatedCompression {
            let text = NSMutableAttributedString()
            for piece in inline.displayPieces(inline.plainText) {
                text.append(NSAttributedString(string: piece.text, attributes: attributes(piece.format, scale: 1)))
            }
            let natural = text.size()
            let width = compress ? min(natural.width, natural.height) : natural.width
            let size = CGSize(width: ceil(natural.height), height: ceil(width))
            let inset = max(0, size.height - natural.height) / 2
            return textAttachment(size: size, font: font, label: inline.plainText, context: context, inset: inset) {
                guard let graphics = PlatformGraphics.currentContext else { return }
                graphics.saveGState()
                defer { graphics.restoreGState() }
                graphics.translateBy(x: 0, y: size.height)
                graphics.rotate(by: -.pi / 2)
                graphics.scaleBy(x: width / natural.width, y: 1)
                text.draw(at: .zero)
            }
        }
        guard let rows = inline.combinedRows, let brackets = inline.combinedBrackets else { return nil }
        let left = NSAttributedString(string: String(brackets.prefix(1)), attributes: full)
        let right = NSAttributedString(string: String(brackets.suffix(1)), attributes: full)
        let lines = rows.map { row in
            let line = NSMutableAttributedString()
            for piece in row {
                line.append(NSAttributedString(string: piece.text, attributes: attributes(piece.format, scale: 0.5)))
            }
            return line
        }
        let width = max(lines[0].size().width, lines[1].size().width)
        let height = lines[0].size().height + lines[1].size().height
        let size = CGSize(width: ceil(left.size().width + width + right.size().width), height: ceil(max(height, left.size().height)))
        return textAttachment(size: size, font: font, label: inline.plainText, context: context) {
            left.draw(at: CGPoint(x: 0, y: (size.height - left.size().height) / 2))
            var y = (size.height - height) / 2
            for line in lines {
                line.draw(at: CGPoint(x: left.size().width + (width - line.size().width) / 2, y: y))
                y += line.size().height
            }
            right.draw(at: CGPoint(x: left.size().width + width, y: (size.height - right.size().height) / 2))
        }
    }

    private static func rubyAttachment(
        _ base: String, ruby: Inline.Ruby, paragraph: Paragraph, context: RenderContext
    ) -> NSTextAttachment? {
        func line(_ string: String, _ style: RunStyle) -> NSAttributedString {
            NSAttributedString(string: string, attributes: Typography.runAttributes(
                style, paragraph: paragraph.properties, hyperlink: nil, context: context
            ))
        }
        let main = line(base, ruby.baseStyle)
        let reading = line(ruby.reading, ruby.readingStyle)
        let body = main.size(), guide = reading.size()
        let font = main.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        let guideFont = reading.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        let above = max(guide.height, CGFloat(ruby.raise ?? 0) / 2 + (guideFont?.ascender ?? 0) - (font?.ascender ?? 0))
        let size = CGSize(width: ceil(max(body.width, guide.width)), height: ceil(above + body.height))
        func offset(_ width: CGFloat) -> CGFloat {
            switch ruby.alignment {
            case "left": return 0
            case "right": return size.width - width
            default: return (size.width - width) / 2
            }
        }
        return textAttachment(size: size, font: font, label: "\(base)（\(ruby.reading)）", context: context) {
            reading.draw(at: CGPoint(x: offset(guide.width), y: 0))
            main.draw(at: CGPoint(x: offset(body.width), y: above))
        }
    }

    private static func textAttachment(
        size: CGSize, font: PlatformFont?, label: String, context: RenderContext, inset: CGFloat = 0, draw: () -> Void
    ) -> NSTextAttachment? {
        guard size.width > 0, size.width <= 4096, size.height > 0, size.height <= 1024 else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = PlatformImage.drawn(size: size) { _ in draw() }
        #if canImport(UIKit)
        attachment.accessibilityLabel = label
        #else
        attachment.image?.accessibilityDescription = label
        #endif
        let scale = min(1, max(1, context.contentWidth) / size.width)
        attachment.bounds = CGRect(x: 0, y: ((font?.descender ?? 0) - inset) * scale, width: size.width * scale, height: size.height * scale)
        return attachment
    }

    public static func equationAttachment(
        _ xml: String, attributes: [NSAttributedString.Key: Any], context: RenderContext, paragraph: ParagraphProperties? = nil
    ) -> NSTextAttachment {
        let font = attributes[.font] as? PlatformFont ?? .systemFont(ofSize: 11)
        let color = attributes[.foregroundColor] as? PlatformColor ?? context.defaultTextColor
        let attachment = NSTextAttachment()
        let defaults = paragraph.map { context.styles.mathDefaults.resolving(context.styles.resolvedParagraphProperties($0)) }
            ?? context.styles.mathDefaults
        guard let drawn = context.images.equation(xml, fontSize: font.pointSize, color: color, maxWidth: context.contentWidth, defaults: defaults) else { return attachment }
        attachment.image = drawn.image
        let scale = min(1, max(1, context.contentWidth) / max(1, drawn.image.size.width))
        attachment.bounds = CGRect(
            x: 0, y: -drawn.descent * scale, width: drawn.image.size.width * scale, height: drawn.image.size.height * scale
        )
        return attachment
    }

    // MARK: - Blocks

    /// How the line of a block's pictures is set: tight, so rows sit flush.
    /// A kept block's pictures hold its own spacing, so it has none of its own after it.
    public static func blockParagraphStyle(for block: Block? = nil) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        if case .preserved = block { style.paragraphSpacing = 0 } else { style.paragraphSpacing = 6 }
        style.lineSpacing = 0
        if case .table(let table) = block {
            let indent = table.alignment == nil ? CGFloat(max(0, table.indent ?? 0)) / 20 : 0
            switch table.visualAlignment {
            case .center: style.alignment = .center
            case .trailing:
                style.alignment = .right
                style.tailIndent = -indent
            default:
                style.firstLineHeadIndent = indent
                style.headIndent = indent
            }
        }
        return style
    }

    public static var blockFont: PlatformFont { .systemFont(ofSize: 1) }

    public static func renderBlock(_ block: Block, context: RenderContext, onPage: Bool = false) -> NSAttributedString {
        let output = NSMutableAttributedString()
        var lineAttributes: [NSAttributedString.Key: Any] = [
            .font: blockFont, .paragraphStyle: blockParagraphStyle(for: block),
        ]
        var tableOffset: CGFloat?
        var counts: [Int] = []
        let pictures: [(image: PlatformImage, rowID: TableRow.ID?, widths: [CGFloat])]
        switch block {
        case .table(let table):
            var fitted = table
            var rowContext = context
            if onPage, let span = table.pageSpan(in: context.pageSetup) {
                rowContext.contentWidth = span.width
                fitted.preferredWidth = span.width
                fitted.preferredFraction = nil
                tableOffset = span.offset
                lineAttributes[.paragraphStyle] = blockParagraphStyle()
            }
            let rows = TableRenderer.renderedRows(fitted, context: rowContext, onPage: onPage)
            let (merges, groups) = table.paginationRowCounts(styles: context.styles)
            let starts = rows.indices.filter { $0 == 0 || rows[$0].rowID != rows[$0 - 1].rowID } + [rows.count]
            counts = Array(repeating: 1, count: rows.count)
            if starts.count == groups.count + 1 {
                let heights = rows.reduce(into: [CGFloat.zero]) { totals, row in
                    totals.append((totals.last ?? 0) + row.image.size.height)
                }
                let headers = table.rows.prefix { $0.isHeader }.count
                let headerHeight = heights[starts[headers]]
                for source in groups.indices where groups[source] > 1 {
                    let start = starts[source]
                    let end = starts[source + groups[source]]
                    let room = context.contentHeight - (source >= headers ? headerHeight : 0)
                    if heights[end] - heights[start] <= room {
                        counts[start] = end - start
                    } else if source == 0, headers > 0, headers < groups.count {
                        let firstGroup = starts[headers + merges[headers]]
                        counts[start] = heights[firstGroup] <= room ? firstGroup : starts[headers] + 1
                    } else if merges[source] > 1 {
                        counts[start] = starts[source + merges[source]] - start
                    }
                }
            }
            pictures = rows.map { ($0.image, $0.rowID, $0.widths) }
        case .preserved(let preserved):
            pictures = PreservedRenderer.images(preserved, context: context).map { ($0, nil, []) }
        case .paragraph:
            pictures = []
        }
        var floating = false
        if onPage, case .table(let table) = block, table.position != nil,
           pictures.reduce(CGFloat.zero, { $0 + $1.image.size.height }) <= context.contentHeight {
            floating = true
            let style = NSMutableParagraphStyle()
            style.maximumLineHeight = 0.1
            lineAttributes[.paragraphStyle] = style
        }
        for (index, picture) in pictures.enumerated() {
            let attachment = BlockAttachment()
            attachment.block = block
            attachment.rowID = picture.rowID
            attachment.tableOffset = tableOffset
            attachment.columnWidths = picture.widths
            attachment.floatingRow = floating
            if !floating, counts.indices.contains(index), counts[index] > 1 {
                attachment.mergedHeight = pictures[index..<(index + counts[index])].reduce(0) { $0 + $1.image.size.height }
            }
            attachment.image = picture.image
            attachment.bounds = CGRect(origin: .zero, size: floating ? CGSize(width: 0.01, height: 0.01) : picture.image.size)
            var attributes = lineAttributes
            attributes[.attachment] = attachment
            output.append(NSAttributedString(string: TextCharacters.attachment, attributes: attributes))
            if !floating && index < pictures.count - 1 {
                output.append(NSAttributedString(string: TextCharacters.lineBreak, attributes: lineAttributes))
            }
        }
        var markAttributes = lineAttributes
        markAttributes[.librettoBlock] = BlockBox(block)
        output.append(NSAttributedString(string: "\n", attributes: markAttributes))
        return output
    }

    // MARK: - Restyling

    /// Recomputes how the paragraphs touching `range` look from the model
    /// their attributes carry, after the model in them was changed.
    public static func restyle(
        _ storage: NSMutableAttributedString, paragraphsIn range: NSRange, finalParagraph: Paragraph,
        context: RenderContext
    ) {
        let string = storage.string as NSString
        let covered = string.paragraphRange(for: NSRange(
            location: min(range.location, string.length), length: min(range.length, string.length - min(range.location, string.length))
        ))
        storage.beginEditing()
        var location = covered.location
        repeat {
            let paragraphRange = string.paragraphRange(for: NSRange(location: location, length: 0))
            restyleParagraph(storage, range: paragraphRange, finalParagraph: finalParagraph, context: context)
            location = NSMaxRange(paragraphRange)
        } while location < NSMaxRange(covered)
        respace(storage, around: covered, finalParagraph: finalParagraph, styles: context.styles)
        storage.endEditing()
    }

    // MARK: - Contextual spacing

    /// Leaves out the space before and after paragraphs set to drop it next
    /// to a paragraph of the same style (`w:contextualSpacing`), for the
    /// paragraphs touching `range` and those either side of them.
    public static func respace(
        _ storage: NSMutableAttributedString, around range: NSRange, finalParagraph: Paragraph, styles: StyleSheet
    ) {
        let string = storage.string as NSString
        guard string.length > 0 else { return }
        let start = min(range.location, string.length)
        var covered = string.paragraphRange(for: NSRange(location: start, length: min(range.length, string.length - start)))
        if covered.location > 0 {
            covered = NSUnionRange(covered, string.paragraphRange(for: NSRange(location: covered.location - 1, length: 0)))
        }
        if NSMaxRange(covered) < string.length {
            covered = NSUnionRange(covered, string.paragraphRange(for: NSRange(location: NSMaxRange(covered), length: 0)))
        }

        func paragraph(in paragraphRange: NSRange) -> Paragraph? {
            if paragraphRange.length > 0,
               storage.attribute(.librettoBlock, at: NSMaxRange(paragraphRange) - 1, effectiveRange: nil) != nil { return nil }
            return paragraphBox(in: storage, paragraphRange: paragraphRange)?.paragraph ?? finalParagraph
        }
        func paragraphRange(before range: NSRange) -> NSRange? {
            range.location > 0 ? string.paragraphRange(for: NSRange(location: range.location - 1, length: 0)) : nil
        }
        func paragraphRange(after range: NSRange) -> NSRange? {
            NSMaxRange(range) < string.length ? string.paragraphRange(for: NSRange(location: NSMaxRange(range), length: 0)) : nil
        }

        var location = covered.location
        repeat {
            let current = string.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(current)
            guard current.length > 0, let own = paragraph(in: current),
                  let style = storage.attribute(.paragraphStyle, at: current.location, effectiveRange: nil) as? NSParagraphStyle
            else { continue }
            let spacing = styles.paragraphSpacing(
                styles.resolvedParagraphProperties(own.properties),
                previous: paragraphRange(before: current).flatMap(paragraph),
                next: paragraphRange(after: current).flatMap(paragraph)
            )
            let before = CGFloat(spacing.before) / 20
            let after = CGFloat(spacing.after) / 20
            guard style.paragraphSpacingBefore != before || style.paragraphSpacing != after,
                  let adjusted = style.mutableCopy() as? NSMutableParagraphStyle else { continue }
            adjusted.paragraphSpacingBefore = before
            adjusted.paragraphSpacing = after
            storage.addAttribute(.paragraphStyle, value: adjusted, range: current)
        } while location < NSMaxRange(covered)
    }

    /// The box of the paragraph a range of text belongs to: its mark's, or
    /// failing that, its first character's.
    public static func paragraphBox(
        in storage: NSAttributedString, paragraphRange range: NSRange
    ) -> ParagraphBox? {
        guard range.length > 0 else { return nil }
        let last = NSMaxRange(range) - 1
        let string = storage.string as NSString
        if string.character(at: last) == TextCharacters.paragraphBreakUnit,
           let box = storage.attribute(.librettoParagraph, at: last, effectiveRange: nil) as? ParagraphBox {
            return box
        }
        return storage.attribute(.librettoParagraph, at: range.location, effectiveRange: nil) as? ParagraphBox
    }

    private static func finishSpacing(
        _ text: NSMutableAttributedString, in range: NSRange, paragraph: Paragraph, context: RenderContext
    ) {
        let properties = context.styles.resolvedParagraphProperties(paragraph.properties)
        if properties.spaceLatin == true || properties.spaceDigits == true {
            enum Kind { case east, narrow, other }
            var previous = Kind.other
            var last = NSRange(location: range.location, length: 0)
            for character in (text.string as NSString).substring(with: range) {
                let current = NSRange(location: NSMaxRange(last), length: character.utf16.count)
                guard let scalar = character.unicodeScalars.first else { continue }
                let kind: Kind
                if character.isLetter && FontScripts.isEastAsian(scalar) && !(0xFF01...0xFF60).contains(scalar.value) {
                    kind = .east
                } else if (properties.spaceDigits == true && (48...57).contains(scalar.value))
                    || (properties.spaceLatin == true && character.isLetter && scalar.value < 0x0250) {
                    kind = .narrow
                } else {
                    kind = .other
                }
                if (kind == .east && previous == .narrow) || (kind == .narrow && previous == .east) {
                    let east = kind == .east ? current : last
                    if let font = text.attribute(.font, at: east.location, effectiveRange: nil) as? PlatformFont {
                        let kern = text.attribute(.kern, at: last.location, effectiveRange: nil) as? CGFloat ?? 0
                        text.addAttribute(.kern, value: kern + font.pointSize / 8, range: last)
                    }
                }
                previous = kind
                last = current
            }
        }
        text.enumerateAttribute(.librettoFitText, in: range) { value, group, _ in
            guard let fit = value as? RunStyle.FitText else { return }
            let natural = text.attributedSubstring(from: group).size().width
            guard natural > 0 else { return }
            let factor = Double(fit.width) / 20 / natural
            text.addAttribute(.expansion, value: log(min(100, max(0.01, factor))), range: group)
        }
    }

    private static let displayKeys: [NSAttributedString.Key] = [
        .font, .foregroundColor, .backgroundColor, .underlineStyle, .strikethroughStyle, .baselineOffset,
        .underlineColor, .strikethroughColor, .kern, .expansion, .strokeWidth, .strokeColor, .shadow, .librettoAllCaps, .librettoHidden,
        .librettoWavyUnderline, .librettoEmphasis, .librettoCharacterBorder, .librettoFitText, .librettoGlow, .librettoReflection, .librettoGradient, .librettoStrokeGradient,
    ]

    private static func restyleParagraph(
        _ storage: NSMutableAttributedString, range: NSRange, finalParagraph: Paragraph, context: RenderContext
    ) {
        guard range.length > 0 else { return }
        if storage.attribute(.librettoBlock, at: NSMaxRange(range) - 1, effectiveRange: nil) != nil { return }
        let paragraph = paragraphBox(in: storage, paragraphRange: range)?.paragraph ?? finalParagraph
        let label = storage.attribute(.librettoListLabel, at: range.location, effectiveRange: nil) as? ListLabelBox
        let style = paragraphStyle(paragraph, context: context, label: label)
        storage.addAttribute(.paragraphStyle, value: style, range: range)
        storage.addAttribute(.librettoParagraph, value: ParagraphBox(paragraph), range: range)
        if let dropCap = context.styles.resolvedParagraphProperties(paragraph.properties).dropCap {
            storage.addAttribute(.librettoDropCap, value: DropCapBox(dropCap), range: range)
        } else {
            storage.removeAttribute(.librettoDropCap, range: range)
        }

        storage.enumerateAttribute(.librettoRun, in: range) { value, runRange, _ in
            if storage.attribute(.attachment, at: runRange.location, effectiveRange: nil) is BlockAttachment { return }
            let box = value as? RunBox
            for key in displayKeys { storage.removeAttribute(key, range: runRange) }
            storage.addAttributes(
                Typography.runAttributes(
                    box?.format.style ?? RunStyle(), paragraph: paragraph.properties,
                    hyperlink: box?.hyperlink, revision: box?.revision, context: context
                ),
                range: runRange
            )
        }
        let last = NSMaxRange(range) - 1
        if (storage.string as NSString).character(at: last) == TextCharacters.paragraphBreakUnit {
            let mark = NSRange(location: last, length: 1)
            for key in [NSAttributedString.Key.backgroundColor, .librettoEmphasis, .librettoCharacterBorder, .librettoFitText, .librettoReflection, .librettoGradient, .librettoStrokeGradient] {
                storage.removeAttribute(key, range: mark)
            }
        }
        finishSpacing(storage, in: range, paragraph: paragraph, context: context)
    }

    /// Renumbers every list paragraph, after paragraphs came or went or
    /// changed list.
    public static func relabel(_ storage: NSMutableAttributedString, finalParagraph: Paragraph, context: RenderContext)
        -> [NSRange] {
        var labeler = ListLabeler(context: context)
        var changed: [NSRange] = []
        let string = storage.string as NSString
        var location = 0
        storage.beginEditing()
        while location < string.length || (location == string.length && location == 0) {
            let range = string.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(range) }
            guard range.length > 0 else { break }
            if storage.attribute(.librettoBlock, at: NSMaxRange(range) - 1, effectiveRange: nil) != nil { continue }
            let paragraph = paragraphBox(in: storage, paragraphRange: range)?.paragraph ?? finalParagraph
            let label = labeler.label(for: paragraph.properties)
            let existing = storage.attribute(.librettoListLabel, at: range.location, effectiveRange: nil) as? ListLabelBox
            guard existing != label else { continue }
            if let label {
                storage.addAttribute(.librettoListLabel, value: label, range: range)
            } else {
                storage.removeAttribute(.librettoListLabel, range: range)
            }
            if (existing == nil) != (label == nil) || existing?.textStart != label?.textStart { changed.append(range) }
        }
        storage.endEditing()
        return changed
    }
}
#endif
