#if canImport(UIKit) || canImport(AppKit)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Draws headers and footers as the body is drawn: their paragraphs, tables and pictures laid out
/// in their own formatting, with their fields worked out for each page.
public final class HeaderFooterRenderer {
    public let context: RenderContext
    private var layouts: [String: Layout] = [:]

    public init(context: RenderContext) {
        self.context = context
    }

    /// Whether what it has laid out still stands for a document rendered with `other`.
    public func matches(_ other: RenderContext) -> Bool {
        context.fieldProperties == other.fieldProperties && context.scheme == other.scheme && context.styles == other.styles && context.numbering == other.numbering
            && context.defaultTabInterval == other.defaultTabInterval
    }

    /// Draws page `page`'s header and footer into the current context, the page's top left corner at the origin.
    public func draw(_ texts: WordDocumentHeaderFooter, page: Int, of count: Int, shape: PageGeometry.Shape) {
        let section = texts.section(forPage: page)
        let number = (texts.chapterPrefix(forPage: page) ?? "")
            + ListCounter.format(texts.pageNumber(forPage: page), as: section.pageNumberFormat ?? "decimal")
        let header = texts.header(forPage: page)
        let footer = texts.footer(forPage: page)
        if let watermark = header?.watermark ?? footer?.watermark { draw(watermark, shape: shape) }
        if let header {
            layout(header, texts: texts, page: page, number: number, count: count, shape: shape, top: section.headerDistance)?.draw()
        }
        if let footer, let measured = layout(footer, texts: texts, page: page, number: number, count: count, shape: shape, top: 0) {
            let top = max(0, shape.size.height - section.footerDistance - measured.height)
            if measured.hasFloats {
                layout(footer, texts: texts, page: page, number: number, count: count, shape: shape, top: top)?.draw()
            } else {
                measured.draw(offset: top)
            }
        }
    }

    /// How tall page `page`'s header is, from the page's top edge to the foot of its last line.
    public func headerBottom(_ texts: WordDocumentHeaderFooter, page: Int, of count: Int, shape: PageGeometry.Shape) -> CGFloat {
        guard let header = texts.header(forPage: page) else { return 0 }
        let section = texts.section(forPage: page)
        let number = ListCounter.format(texts.pageNumber(forPage: page), as: section.pageNumberFormat ?? "decimal")
        guard let layout = layout(header, texts: texts, page: page, number: number, count: count, shape: shape, top: section.headerDistance) else { return 0 }
        return section.headerDistance + layout.height
    }

    private func layout(
        _ text: HeaderFooterText, texts: WordDocumentHeaderFooter, page: Int, number: String, count: Int, shape: PageGeometry.Shape, top: CGFloat
    ) -> Layout? {
        let titles = text.styleReferences.map { texts.styleText($0.style, on: page, last: $0.last) ?? "" }
        let key = [
            titles.joined(separator: "\u{2}"),
            text.partPath ?? "", text.isFooter ? "f" : "h", text.isEdited ? text.text : "", "\(text.alignment)", number, "\(count)",
            "\(shape.size)", "\(shape.margins.left)", "\(shape.margins.right)", "\(top)", "\(text.blocks.count)",
        ].joined(separator: "\u{1}")
        if let cached = layouts[key] { return cached }
        var environment = FieldEnvironment(pageOfParagraph: { _ in nil }, pageCount: count)
        environment.properties = context.fieldProperties
        environment.pageNumberText = number
        environment.styleReference = { style, _, last in texts.styleText(style, on: page, last: last) }
        let blocks = Self.resolved(
            Fields.update(HeaderFooterReader.blocks(of: text, styles: context.styles), environment: environment),
            environment: environment
        )
        guard !blocks.isEmpty else { return nil }
        var context = context
        if let path = text.partPath { context.package = context.package.seen(fromPartAt: path) }
        context.contentWidth = shape.contentWidth
        context.contentHeight = shape.size.height
        context.linePitch = nil
        context.noteNumbers = [:]
        let layout = Layout(blocks: blocks, shape: shape, top: top, context: context)
        if layouts.count > 200 { layouts.removeAll() }
        layouts[key] = layout
        return layout
    }

    /// The blocks with their simple fields worked out as their other fields are, and nothing
    /// standing in for what is not drawn.
    private static func resolved(_ blocks: [Block], environment: FieldEnvironment) -> [Block] {
        var sequences: [String: Int] = [:]
        func resolve(_ blocks: [Block]) -> [Block] {
            blocks.map { block in
                switch block {
                case .paragraph(var paragraph):
                    for index in paragraph.inlines.indices {
                        switch paragraph.inlines[index].content {
                        case .runChild(let xml, "\u{25A2}"?):
                            paragraph.inlines[index].content = .runChild(xml: xml, display: nil)
                        case .paragraphChild(let xml, _):
                            guard !xml.contains("fldLock=\"1\""), !xml.contains("fldLock=\"true\""), !xml.contains("fldLock=\"on\""),
                                  let match = xml.firstMatch(of: #/^<(?:[\w.\-]+:)?fldSimple\s[^>]*?instr="([^"]*)"/#),
                                  let result = Fields.result(
                                      of: Fields.words(XMLLite.unescape(String(match.output.1))), paragraph: paragraph,
                                      environment: environment, bookmarks: [:], sequences: &sequences
                                  ) else { continue }
                            paragraph.inlines[index].content = .paragraphChild(xml: xml, display: result)
                            paragraph.inlines[index].displayRuns = nil
                        default: continue
                        }
                    }
                    return .paragraph(paragraph)
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            table.rows[row].cells[cell].blocks = resolve(table.rows[row].cells[cell].blocks)
                        }
                    }
                    return .table(table)
                case .preserved(var preserved):
                    preserved.content = resolve(preserved.content)
                    return .preserved(preserved)
                }
            }
        }
        return resolve(blocks)
    }

    private func draw(_ watermark: Watermark, shape: PageGeometry.Shape) {
        guard let graphics = PlatformGraphics.currentContext, !watermark.text.isEmpty else { return }
        let width = watermark.width > 0 ? CGFloat(watermark.width) : shape.contentWidth * 0.9
        var style = RunStyle()
        style.fontName = watermark.fontName
        style.fontSize = 200
        let probe = Typography.font(for: style, styles: context.styles)
        let measured = (watermark.text as NSString).size(withAttributes: [.font: probe])
        guard measured.width > 0 else { return }
        var size = probe.pointSize * width / measured.width
        if watermark.height > 0 { size = min(size, probe.pointSize * CGFloat(watermark.height) / measured.height * 1.4) }
        let font = probe.withSize(size)
        let color = ObjectRenderer.color(watermark.colorHex, fallback: .lightGray)
        let text = NSAttributedString(string: watermark.text, attributes: [
            .font: font, .foregroundColor: color.withAlphaComponent(CGFloat(min(1, max(0.05, watermark.opacity)))),
        ])
        let bounds = text.size()
        graphics.saveGState()
        graphics.translateBy(x: shape.size.width / 2, y: shape.size.height / 2)
        graphics.rotate(by: CGFloat(watermark.rotation) * .pi / 180)
        text.draw(at: CGPoint(x: -bounds.width / 2, y: -bounds.height / 2))
        graphics.restoreGState()
    }

    /// One header or footer laid out on a page of its own, shaped like the page it is drawn on
    /// and long enough that it never runs out.
    private final class Layout {
        private let storage: NSTextStorage
        private let manager: PageLayoutManager
        private let container = PageTextContainer()
        private let origin: CGPoint
        private var glyphs = NSRange(location: 0, length: 0)
        private(set) var height: CGFloat = 0
        var hasFloats: Bool { !manager.floatsByPage.isEmpty }

        init(blocks: [Block], shape: PageGeometry.Shape, top: CGFloat, context: RenderContext) {
            var page = shape
            page.margins.top = top
            page.margins.bottom = 0
            page.size.height += 20_000
            storage = NSTextStorage(attributedString: DocumentRenderer.render(blocks, context: context).string)
            // Its last paragraph ended like the others, so it keeps the space after it and its lines.
            if storage.length > 0 {
                storage.append(NSAttributedString(string: "\n", attributes: storage.attributes(at: storage.length - 1, effectiveRange: nil)))
            }
            manager = PageLayoutManager(geometry: PageGeometry(shapes: [page], gap: 0))
            manager.drawsFloatsWithText = false
            manager.styles = context.styles
            manager.scheme = context.scheme
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            manager.layOutPages(in: container, startingWith: 1)
            let geometry = manager.geometry
            origin = CGPoint(x: geometry.textLeft, y: top - geometry.textTop(0))
            glyphs = manager.glyphRange(for: container)
            guard glyphs.length > 0 else { return }
            var bottom: CGFloat = geometry.textTop(0)
            manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, _ in bottom = max(bottom, rect.maxY) }
            height = bottom - geometry.textTop(0)
        }

        func draw(offset: CGFloat = 0) {
            let origin = CGPoint(x: origin.x, y: origin.y + offset)
            manager.drawFloats(onPage: 0, behindText: true, at: origin)
            if glyphs.length > 0 {
                manager.drawBackground(forGlyphRange: glyphs, at: origin)
                manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
            }
            manager.drawFloats(onPage: 0, behindText: false, at: origin)
        }
    }
}
#endif
