#if canImport(UIKit) || canImport(AppKit)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Prints a document to PDF, laid out in pages exactly as the page view shows it.
public enum PDFExporter: Sendable {
    public static func data(from document: WordDocument) -> Data {
        let pages = PrintedPages(document: document)
        return PlatformGraphics.pdf(pages: pages.sizes) { page, _ in pages.draw(page) }
    }
}

/// A document laid out in pages for printing, each page drawn on its own:
/// what the PDF holds, and what rendering tests compare page by page.
public final class PrintedPages {
    /// The size of each page, in points.
    public let sizes: [CGSize]
    public var count: Int { sizes.count }

    private let storage: NSTextStorage
    private let layoutManager: PageLayoutManager
    private let container: NSTextContainer
    private let texts: WordDocumentHeaderFooter
    private let lineNumbers: [Int: [PageLayoutManager.LineNumberMark]]

    public init(document: WordDocument) {
        let context = RenderContext(document: document, scheme: .light, images: ImageStore())
        let rendered = DocumentRenderer.render(document.body, context: context, finalSection: document.pageSetup)

        storage = NSTextStorage(attributedString: rendered.string)
        if let language = document.sourceLanguage {
            SyntaxHighlighter.apply(language, to: storage, scheme: .light, plainColor: context.defaultTextColor)
        }
        layoutManager = PageLayoutManager(geometry: PageGeometry(setup: document.pageSetup, gap: 0))
        // A page's floating pictures may sit in its margins, or cover it, past what its text is clipped to.
        layoutManager.drawsFloatsWithText = false
        layoutManager.styles = document.styles
        layoutManager.footnotes = NoteLayout.notes(in: storage, document: document, context: context)
        layoutManager.sections = SectionLayout.spans(in: storage, final: document.pageSetup)
        container = PageTextContainer()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        let pages = layoutManager.layOutPages(in: container, startingWith: 4)
        // The pages as they settled, each section's at its own size.
        let geometry = layoutManager.geometry
        texts = WordDocumentHeaderFooter(
            document: document, layout: layoutManager, pages: pages
        )
        sizes = (0..<pages).map { geometry.shape($0).size }
        lineNumbers = layoutManager.lineNumberMarks()
    }

    /// Draws one page, top down, in the current context, from its top left corner.
    public func draw(_ page: Int) {
        guard let graphics = PlatformGraphics.currentContext else { return }
        let geometry = layoutManager.geometry
        let shape = geometry.shape(page)
        let top = geometry.textTop(page)
        let visible = CGRect(x: 0, y: top, width: geometry.contentWidth, height: shape.contentHeight)
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let origin = CGPoint(x: geometry.textLeft, y: shape.margins.top - top)

        layoutManager.drawFloats(onPage: page, behindText: true, at: origin)
        graphics.saveGState()
        graphics.clip(to: CGRect(
            x: shape.margins.left - 40, y: shape.margins.top - 2,
            width: shape.contentWidth + 80, height: shape.contentHeight + 4
        ))
        layoutManager.drawBackground(forGlyphRange: glyphs, at: origin)
        layoutManager.drawGlyphs(forGlyphRange: glyphs, at: origin)
        graphics.restoreGState()
        layoutManager.drawFloats(onPage: page, behindText: false, at: origin)

        if let borders = texts.pageBorders(forPage: page) {
            PageBorderDrawing.draw(borders, shape: shape, scheme: .light, automatic: .black)
        }
        PageLayoutManager.drawLineNumbers(lineNumbers[page] ?? [], shape: shape, color: .darkGray)
        HeaderFooterDrawing.draw(texts, page: page, of: count, shape: shape, color: .darkGray)
        if let notes = layoutManager.notesByPage[page], let height = layoutManager.noteHeights[page] {
            PageLayoutManager.drawNotes(notes, in: CGRect(
                x: shape.margins.left, y: shape.margins.top + shape.contentHeight - height,
                width: shape.contentWidth, height: height
            ), color: .black)
        }
    }

    /// One page as a picture on white paper, `scale` pixels to the point.
    public func image(_ page: Int, scale: CGFloat = 1) -> CGImage? {
        PlatformGraphics.bitmap(size: sizes[page], scale: scale) { [self] context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: sizes[page]))
            draw(page)
        }
    }
}

/// The header and footer, drawn as plain text in the page's margins.
public enum HeaderFooterDrawing: Sendable {
    public static var font: PlatformFont { .systemFont(ofSize: 9) }

    public static func frames(_ section: WordDocumentHeaderFooter.Section, shape: PageGeometry.Shape) -> (header: CGRect, footer: CGRect) {
        let header = CGRect(
            x: shape.margins.left, y: section.headerDistance,
            width: shape.contentWidth, height: max(12, shape.margins.top - section.headerDistance)
        )
        let footerHeight: CGFloat = 24
        let footer = CGRect(
            x: shape.margins.left, y: shape.size.height - section.footerDistance - footerHeight,
            width: shape.contentWidth, height: footerHeight
        )
        return (header, footer)
    }

    /// `number` is the page number to show, not the page's place in the document.
    public static func attributed(
        _ text: HeaderFooterText, number: Int, of count: Int, format: String? = nil, chapter: String? = nil, color: PlatformColor
    )
        -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        switch text.alignment {
        case .center: style.alignment = .center
        case .trailing: style.alignment = .right
        default: style.alignment = .natural
        }
        // Tabs in headers usually push text to the centre and right tab stops Word's styles define.
        let resolved = text.resolved(page: number, of: count, format: format, chapter: chapter).replacingOccurrences(of: "\t", with: "    ")
        return NSAttributedString(
            string: resolved, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]
        )
    }

    public static func draw(_ texts: WordDocumentHeaderFooter, page: Int, of count: Int, shape: PageGeometry.Shape, color: PlatformColor) {
        let section = texts.section(forPage: page)
        let frames = frames(section, shape: shape)
        let number = texts.pageNumber(forPage: page)
        let chapter = texts.chapterPrefix(forPage: page)
        if let header = texts.header(forPage: page) {
            attributed(header, number: number, of: count, format: section.pageNumberFormat, chapter: chapter, color: color)
                .draw(with: frames.header, options: [.usesLineFragmentOrigin], context: nil)
        }
        if let footer = texts.footer(forPage: page) {
            let text = attributed(footer, number: number, of: count, format: section.pageNumberFormat, chapter: chapter, color: color)
            let height = text.boundingRect(
                with: CGSize(width: frames.footer.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin], context: nil
            ).height
            var frame = frames.footer
            frame.origin.y = frame.maxY - ceil(height)
            frame.size.height = ceil(height)
            text.draw(with: frame, options: [.usesLineFragmentOrigin], context: nil)
        }
    }
}
/// The lines a section draws around its pages.
public enum PageBorderDrawing: Sendable {
    /// Draws into the current context, the page's top-left corner at the origin.
    /// `automatic` is the colour of a line that has none of its own.
    public static func draw(_ borders: PageBorders, shape: PageGeometry.Shape, scheme: ColorScheme, automatic: PlatformColor) {
        guard let context = PlatformGraphics.currentContext else { return }
        let page = CGRect(origin: .zero, size: shape.size)
        let text = CGRect(
            x: shape.margins.left, y: shape.margins.top, width: shape.contentWidth, height: shape.contentHeight
        )
        func inset(_ side: PageBorders.Side) -> CGFloat {
            guard let line = borders.lines[side] else { return 0 }
            return CGFloat(line.space) + CGFloat(line.width) / 2
        }
        let frame = borders.fromPageEdge
            ? CGRect(
                x: page.minX + inset(.left), y: page.minY + inset(.top),
                width: page.width - inset(.left) - inset(.right), height: page.height - inset(.top) - inset(.bottom)
            )
            : CGRect(
                x: text.minX - inset(.left), y: text.minY - inset(.top),
                width: text.width + inset(.left) + inset(.right), height: text.height + inset(.top) + inset(.bottom)
            )
        for side in PageBorders.Side.allCases {
            guard let line = borders.lines[side] else { continue }
            let ends: (CGPoint, CGPoint)
            let outward: CGVector
            switch side {
            case .top: ends = (CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY)); outward = CGVector(dx: 0, dy: -1)
            case .bottom: ends = (CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)); outward = CGVector(dx: 0, dy: 1)
            case .left: ends = (CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.minX, y: frame.maxY)); outward = CGVector(dx: -1, dy: 0)
            case .right: ends = (CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.maxY)); outward = CGVector(dx: 1, dy: 0)
            }
            let color = line.colorHex.flatMap { AdaptiveColor.platformColor(hex: $0, for: scheme, isText: true) } ?? automatic
            let width = CGFloat(line.width)
            let style = line.style.lowercased()
            // A double line is two thin ones either side of the line's middle.
            let strokes: [(offset: CGFloat, width: CGFloat)] = style.hasPrefix("double") || style.hasPrefix("thinthick") || style.hasPrefix("thickthin")
                ? [(-width / 3, max(0.5, width / 3)), (width / 3, max(0.5, width / 3))]
                : [(0, width)]
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            if style.contains("dot") {
                context.setLineDash(phase: 0, lengths: [width, width * 2])
            } else if style.contains("dash") {
                context.setLineDash(phase: 0, lengths: [width * 4, width * 2])
            }
            for stroke in strokes {
                let shift = CGVector(dx: outward.dx * stroke.offset, dy: outward.dy * stroke.offset)
                context.setLineWidth(stroke.width)
                context.move(to: CGPoint(x: ends.0.x + shift.dx, y: ends.0.y + shift.dy))
                context.addLine(to: CGPoint(x: ends.1.x + shift.dx, y: ends.1.y + shift.dy))
                context.strokePath()
            }
            context.restoreGState()
        }
    }
}
#endif
