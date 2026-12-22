import LibrettoEngine
import SwiftUI

/// Mobile view: the document reflowed to the width of the screen, for reading.
///
/// Page size, margins and fixed indents are let go of; text is set at the
/// reader's Dynamic Type size with headings kept in proportion, pictures fit
/// the width, and wide tables scroll sideways rather than shrinking.
struct MobileReaderView: View {
    var document: WordDocument
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = MobileLayout(document: document, scheme: colorScheme)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(layout.items) { item in
                    MobileItemView(item: item)
                }
                Text(String(format: String(localized: "Mobile.WordCount"), document.wordCount))
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 32)
                    .accessibilityIdentifier("wordCount")
            }
            .textSelection(.enabled)
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 96)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemBackground))
        .accessibilityIdentifier("mobileReader")
        // Text sizes are worked out from the Dynamic Type size.
        .id(dynamicTypeSize)
    }
}

// MARK: - Layout

struct MobileItem: Identifiable {
    let id: String
    let content: Content

    enum Content {
        case paragraph(MobileParagraph)
        case spacer
        case image(UIImage, width: CGFloat, label: String? = nil, alignment: Alignment = .center)
        case table(MobileTable)
        /// A footnote or endnote, after the text: its number and its text.
        case note(number: String, text: String)
    }
}

private extension Inline {
    var readerPicture: InlineImage? {
        if case .image(let picture) = content { return picture }
        return displayImage
    }
}

/// Reader text: runs of formatted text, with inline equations standing in the line as their pictures.
struct MobileText {
    enum Piece {
        case text(AttributedString)
        case equation(UIImage, descent: CGFloat, label: String)
        case picture(UIImage, label: String)
    }

    var pieces: [Piece] = []

    mutating func append(_ text: AttributedString) {
        if case .text(let last)? = pieces.last {
            pieces[pieces.count - 1] = .text(last + text)
        } else {
            pieces.append(.text(text))
        }
    }

    mutating func append(_ other: MobileText) {
        for piece in other.pieces {
            if case .text(let text) = piece { append(text) } else { pieces.append(piece) }
        }
    }

    var isBlank: Bool {
        pieces.allSatisfy { piece in
            if case .text(let text) = piece { return text.characters.allSatisfy(\.isWhitespace) }
            return false
        }
    }

    var text: Text {
        if pieces.count == 1, case .text(let only) = pieces[0] { return Text(only) }
        return pieces.reduce(Text(verbatim: "")) { result, piece in
            switch piece {
            case .text(let text):
                return Text("\(result)\(Text(text))")
            case .picture(let image, let label):
                return Text("\(result)\(Text(Image(uiImage: image)).accessibilityLabel(label))")
            case .equation(let image, let descent, let label):
                return Text("\(result)\(Text(Image(uiImage: image)).baselineOffset(-descent).accessibilityLabel(label))")
            }
        }
    }
}

struct MobileParagraph {
    var text: MobileText
    var label: AttributedString?
    var marker: CGImage?
    var markerSize: CGSize = .zero
    var alignment: TextAlignment
    var indent: CGFloat
    var spacingBefore: CGFloat
    var spacingAfter: CGFloat
    var lineSpacing: CGFloat
    var isHeading: Bool
}

struct MobileTable {
    var rows: [[MobileText]]
    /// Each cell's shading, its own or its table style's.
    var fills: [[Color?]]
    var columnCount: Int
    var hasBorders: Bool
}

/// Works out what the reader shows, block by block.
struct MobileLayout {
    let items: [MobileItem]

    init(document: WordDocument, scheme: ColorScheme) {
        let context = RenderContext(document: document, scheme: scheme, images: ImageStore())
        let body = UIFont.preferredFont(forTextStyle: .body).pointSize
        let documentBody = CGFloat(document.styles.resolvedRunStyle(RunStyle(), paragraphStyleID: nil).fontSize ?? 22) / 2
        let builder = MobileTextBuilder(context: context, readerSize: body, documentSize: max(documentBody, 6))
        var labeler = ListLabeler(context: context)
        var items: [MobileItem] = []
        var lastWasSpacer = true

        /// Blocks, and what kept blocks among them hold, in order.
        func add(_ blocks: [Block], prefix: String) {
            for (index, block) in blocks.enumerated() {
                let id = "\(prefix)\(index)-\(block.id)"
                switch block {
                case .paragraph(let paragraph):
                    let label = labeler.label(for: paragraph.properties)
                    // Pictures stand on their own, at the width of the screen.
                    for (offset, inline) in paragraph.inlines.enumerated() {
                        if let image = inline.readerPicture,
                           context.styles.resolvedRunStyle(inline.format.style, paragraphStyleID: paragraph.properties.styleID).isHidden != true,
                           let picture = context.images.image(for: image, in: document.package, scheme: context.scheme) {
                            // An object's picture reaches past its frame as far as it is turned or has effects.
                            let width = image.object == nil ? image.width : picture.size.width
                            items.append(MobileItem(id: "\(id)-image-\(offset)", content: .image(picture, width: width, label: image.isDecorative ? "" : image.altText)))
                            lastWasSpacer = false
                        }
                    }
                    for (offset, inline) in paragraph.inlines.enumerated() {
                        if let (equation, alignment) = builder.displayEquation(inline, paragraph: paragraph) {
                            items.append(MobileItem(id: "\(id)-equation-\(offset)", content: .image(equation, width: equation.size.width, alignment: alignment)))
                            lastWasSpacer = false
                        }
                    }
                    let built = builder.paragraph(paragraph, label: label)
                    if built.text.isBlank, built.label == nil {
                        // Empty paragraphs are how documents make space; one is enough.
                        if !lastWasSpacer { items.append(MobileItem(id: id, content: .spacer)) }
                        lastWasSpacer = true
                    } else {
                        items.append(MobileItem(id: id, content: .paragraph(built)))
                        lastWasSpacer = false
                    }
                case .table(let table):
                    let appearances = TableStyling.appearances(of: table, styles: document.styles)
                    var rows: [[MobileText]] = []
                    var fills: [[Color?]] = []
                    for (rowIndex, row) in table.rows.enumerated() {
                        var texts: [MobileText] = []
                        var colors: [Color?] = []
                        for (cellIndex, cell) in row.cells.enumerated() {
                            let appearance = appearances[rowIndex][cellIndex]
                            let styled = MobileTextBuilder(
                                context: TableStyling.context(context, for: appearance),
                                readerSize: builder.readerSize, documentSize: builder.documentSize
                            )
                            texts.append(cell.verticalMerge == .continue ? MobileText() : styled.cell(cell))
                            colors.append(appearance.fillHex.flatMap {
                                AdaptiveColor.resolve(hex: $0, for: scheme, isText: false)
                            })
                        }
                        rows.append(texts)
                        fills.append(colors)
                    }
                    items.append(MobileItem(id: id, content: .table(MobileTable(
                        rows: rows, fills: fills, columnCount: rows.map(\.count).max() ?? 0,
                        hasBorders: table.hasBorders
                    ))))
                    lastWasSpacer = false
                case .preserved(let preserved):
                    // What it holds, shown as the rest of the document is.
                    add(PreservedRenderer.shownContent(preserved), prefix: "\(id)/")
                }
            }
        }
        add(document.body, prefix: "")
        // Notes come after the text, footnotes then endnotes, in the order they are referred to.
        let notes = Dictionary(document.notes.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        for kind in NoteKind.allCases {
            for reference in NoteNumbering.references(in: document.body) where reference.kind == kind {
                let key = "\(kind.rawValue):\(reference.id)"
                guard seen.insert(key).inserted, let note = notes[key], let number = context.noteNumbers[key] else { continue }
                items.append(MobileItem(id: "note-\(key)", content: .note(number: number, text: note.text)))
            }
        }
        self.items = items
    }
}

/// Builds reader text from paragraphs, at reader sizes.
struct MobileTextBuilder {
    let context: RenderContext
    let readerSize: CGFloat
    let documentSize: CGFloat

    /// Headings grow less than they do on paper, so a title still fits a phone.
    private func scale(forPointSize size: CGFloat) -> CGFloat {
        let target = readerSize * pow(size / documentSize, 0.6)
        return target / max(size, 1)
    }

    func paragraph(_ paragraph: Paragraph, label: ListLabelBox?) -> MobileParagraph {
        let resolved = context.styles.resolvedParagraphProperties(paragraph.properties)
        let indents = Typography.indents(direct: paragraph.properties, resolved: resolved, context: context)
        let text = attributed(paragraph)
        var labelText: AttributedString?
        if let label, !label.text.isEmpty {
            let first = paragraph.inlines.first { if case .text = $0.content { return true } else { return false } }
            labelText = runText(label.text, format: first?.format ?? RunFormat(), paragraph: paragraph)
        }
        let alignment: TextAlignment
        switch resolved.alignment ?? .leading {
        case .center: alignment = .center
        case .trailing: alignment = .trailing
        default: alignment = .leading
        }
        let isHeading = context.styles.headingLevel(ofStyle: paragraph.properties.styleID) != nil
            || context.styles.choice(forStyle: paragraph.properties.styleID) == .title
        let multiple = resolved.lineSpacing?.multiple ?? 1
        return MobileParagraph(
            text: text, label: labelText, marker: label?.picture, markerSize: label?.pictureSize ?? .zero, alignment: alignment,
            indent: min(32, max(0, indents.left - (label == nil ? 0 : 18)) / 2),
            spacingBefore: min(24, CGFloat(resolved.spacingBefore ?? 0) / 20 * 0.8),
            spacingAfter: min(18, max(6, CGFloat(resolved.spacingAfter ?? 0) / 20 * 0.8)),
            lineSpacing: max(0, (multiple - 1) * readerSize * 0.6 + 2),
            isHeading: isHeading
        )
    }

    func cell(_ cell: TableCell) -> MobileText {
        var result = MobileText()
        // A kept block's paragraphs are shown as the cell's own are.
        func shown(_ block: Block) -> [Paragraph] {
            if case .preserved(let kept) = block { return PreservedRenderer.shownContent(kept).flatMap(shown) }
            return block.paragraphs
        }
        for (index, paragraph) in cell.blocks.flatMap(shown).enumerated() {
            if index > 0 { result.append(AttributedString("\n")) }
            result.append(attributed(paragraph, inCell: true))
        }
        return result
    }

    /// A display equation's picture, for the reader to show on its own line.
    func displayEquation(_ inline: Inline, paragraph: Paragraph) -> (UIImage, Alignment)? {
        guard case .paragraphChild(let xml, _) = inline.content else { return nil }
        let defaults = context.styles.mathDefaults.resolving(context.styles.resolvedParagraphProperties(paragraph.properties))
        guard let alignment = MathRenderer.displayAlignment(of: [xml], defaults: defaults),
              let image = equation(xml, format: inline.format, paragraph: paragraph)?.image else { return nil }
        return (image, alignment == .left ? .leading : alignment == .right ? .trailing : .center)
    }

    private func equation(_ xml: String, format: RunFormat, paragraph: Paragraph) -> (image: UIImage, descent: CGFloat)? {
        let resolved = context.styles.resolvedRunStyle(
            format.style, paragraphStyleID: paragraph.properties.styleID ?? context.styles.defaultParagraphStyleID
        )
        let attributes = Typography.runAttributes(
            format.style, paragraph: paragraph.properties, hyperlink: nil, revision: nil, context: context,
            fontScale: scale(forPointSize: CGFloat(resolved.fontSize ?? 22) / 2)
        )
        let font = attributes[.font] as? UIFont ?? .preferredFont(forTextStyle: .body)
        let color = attributes[.foregroundColor] as? UIColor ?? .label
        let defaults = context.styles.mathDefaults.resolving(context.styles.resolvedParagraphProperties(paragraph.properties))
        return context.images.equation(xml, fontSize: font.pointSize, color: color, defaults: defaults)
    }

    /// A paragraph's text; its display equations are left to stand on their own unless `inCell`.
    private func attributed(_ paragraph: Paragraph, inCell: Bool = false) -> MobileText {
        var result = MobileText()
        for inline in paragraph.inlines {
            if context.styles.resolvedRunStyle(inline.format.style, paragraphStyleID: paragraph.properties.styleID).isHidden == true {
                continue
            }
            if let image = inline.readerPicture {
                if inCell, image.width > 0, image.height > 0, image.width.isFinite, image.height.isFinite,
                   let source = context.images.image(for: image, in: context.package, scheme: context.scheme) {
                    let scale = min(1, 96 / max(image.width, image.height))
                    let size = CGSize(width: max(1, image.width * scale), height: max(1, image.height * scale))
                    let thumbnail = UIGraphicsImageRenderer(size: size).image { _ in
                        source.draw(in: CGRect(origin: .zero, size: size))
                    }
                    let label = image.isDecorative ? "" : image.altText ?? String(localized: "Mobile.Picture")
                    result.pieces.append(.picture(thumbnail, label: label))
                }
                continue
            }
            let string: String
            switch inline.content {
            case .text(let text): string = text
            case .tab: string = "  "
            case .lineBreak: string = "\n"
            case .pageBreak, .columnBreak, .image: continue
            case .paragraphChild(let xml, _) where MathRenderer.isEquation(xml):
                if !inCell, MathRenderer.displayAlignment(of: [xml]) != nil { continue }
                if let drawn = equation(xml, format: inline.format, paragraph: paragraph) {
                    result.pieces.append(.equation(drawn.image, descent: drawn.descent, label: LinearMath.linear(fromXML: xml)))
                }
                continue
            case .runChild(_, let display), .paragraphChild(_, let display):
                guard let display, !display.isEmpty else { continue }
                if inline.displayRuns != nil {
                    // Each run it holds in its own formatting.
                    for run in inline.displayPieces(display) {
                        var piece = runText(run.text, format: run.format, paragraph: paragraph, revision: inline.revision)
                        if let url = inline.hyperlink?.url { piece.link = url }
                        result.append(piece)
                    }
                    continue
                }
                string = display
            case .note(let reference):
                guard let number = context.noteNumbers["\(reference.kind.rawValue):\(reference.id)"] else { continue }
                string = number
            }
            var piece = runText(string, format: inline.format, paragraph: paragraph, revision: inline.revision)
            if let url = inline.hyperlink?.url { piece.link = url }
            result.append(piece)
        }
        return result
    }

    private func runText(
        _ string: String, format: RunFormat, paragraph: Paragraph, revision: Revision? = nil
    ) -> AttributedString {
        let resolved = context.styles.resolvedRunStyle(
            format.style, paragraphStyleID: paragraph.properties.styleID ?? context.styles.defaultParagraphStyleID
        )
        let size = CGFloat(resolved.fontSize ?? 22) / 2
        let attributes = Typography.runAttributes(
            format.style, paragraph: paragraph.properties, hyperlink: nil, revision: revision, context: context,
            fontScale: scale(forPointSize: size)
        )
        let text = resolved.allCaps == true ? string.uppercased() : string
        let parts = FontScripts.runs(text, style: resolved, styles: context.styles)
        var piece = AttributedString()
        if parts.isEmpty {
            piece = AttributedString(text)
            if let font = attributes[.font] as? UIFont { piece.font = Font(font) }
        } else {
            for part in parts {
                var segment = AttributedString(String(part.text))
                let style = part.face.applying(to: resolved)
                let pointSize = CGFloat(style.fontSize ?? 22) / 2
                segment.font = Font(Typography.font(for: style, styles: context.styles, scale: scale(forPointSize: pointSize)))
                piece.append(segment)
            }
        }
        if let color = attributes[.foregroundColor] as? UIColor { piece.foregroundColor = Color(uiColor: color) }
        if let background = attributes[.backgroundColor] as? UIColor { piece.backgroundColor = Color(uiColor: background) }
        if attributes[.underlineStyle] != nil { piece.underlineStyle = .single }
        if attributes[.strikethroughStyle] != nil { piece.strikethroughStyle = .single }
        if let offset = attributes[.baselineOffset] as? CGFloat { piece.baselineOffset = offset }
        return piece
    }
}

// MARK: - Views

private struct MobileItemView: View {
    let item: MobileItem

    var body: some View {
        switch item.content {
        case .paragraph(let paragraph):
            MobileParagraphView(paragraph: paragraph)
        case .spacer:
            Spacer().frame(height: 10)
        case .image(let image, let width, let label, let alignment):
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: width)
                .frame(maxWidth: .infinity, alignment: alignment)
                .padding(.vertical, 8)
                .accessibilityLabel(label.map { Text($0) } ?? Text("Mobile.Picture"))
                .accessibilityHidden(label == "")
        case .table(let table):
            MobileTableView(table: table)
                .padding(.vertical, 8)
        case .note(let number, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(number).font(.caption2).foregroundStyle(.secondary).frame(minWidth: 14, alignment: .trailing)
                Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
    }
}

private struct MobileParagraphView: View {
    let paragraph: MobileParagraph

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let marker = paragraph.marker {
                Image(decorative: marker, scale: 1).resizable()
                    .frame(width: paragraph.markerSize.width, height: paragraph.markerSize.height)
                    .frame(minWidth: 16, alignment: .trailing)
            } else if let label = paragraph.label {
                Text(label)
                    .frame(minWidth: 16, alignment: .trailing)
            }
            paragraph.text.text
                .lineSpacing(paragraph.lineSpacing)
                .multilineTextAlignment(paragraph.alignment)
                .frame(maxWidth: .infinity, alignment: frameAlignment)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, paragraph.indent)
        .padding(.top, paragraph.spacingBefore)
        .padding(.bottom, paragraph.spacingAfter)
        .accessibilityAddTraits(paragraph.isHeading ? .isHeader : [])
    }

    private var frameAlignment: Alignment {
        switch paragraph.alignment {
        case .center: return .center
        case .trailing: return .trailing
        default: return .leading
        }
    }
}

private struct MobileTableView: View {
    let table: MobileTable
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// A few columns fit the screen; more scroll sideways at a readable width.
    private var scrolls: Bool { table.columnCount > (horizontalSizeClass == .compact ? 3 : 5) }

    var body: some View {
        if scrolls {
            ScrollView(.horizontal) {
                grid(columnWidth: 150)
            }
            .scrollIndicators(.visible)
        } else {
            grid(columnWidth: nil)
        }
    }

    private func grid(columnWidth: CGFloat?) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(table.rows.indices, id: \.self) { row in
                GridRow {
                    ForEach(0..<table.columnCount, id: \.self) { column in
                        let text = column < table.rows[row].count ? table.rows[row][column] : MobileText()
                        let fill = column < table.fills[row].count ? table.fills[row][column] : nil
                        text.text
                            .font(.subheadline)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(width: columnWidth, alignment: .topLeading)
                            .frame(maxWidth: columnWidth == nil ? .infinity : nil, maxHeight: .infinity, alignment: .topLeading)
                            .background(fill ?? .clear)
                            .border(Color.secondary.opacity(table.hasBorders ? 0.5 : 0.2), width: 0.5)
                    }
                }
            }
        }
    }
}
