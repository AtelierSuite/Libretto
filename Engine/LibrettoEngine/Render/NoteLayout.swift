#if canImport(UIKit) || canImport(AppKit)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Footnotes and endnotes as the page layout sets them: each footnote at
/// the foot of the page its reference is on, the endnotes at the end.
public enum NoteLayout: Sendable {
    public static func notes(
        in text: NSAttributedString, document: WordDocument, context: RenderContext
    ) -> [(location: Int, text: NSAttributedString)] {
        guard !document.notes.isEmpty else { return [] }
        let notes = Dictionary(document.notes.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var footnotes: [(location: Int, text: NSAttributedString)] = []
        var endnotes: [NSAttributedString] = []
        var seen: Set<String> = []
        text.enumerateAttribute(.librettoToken, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let box = value as? InlineBox, case .note(let reference) = box.inline.content else { return }
            let key = "\(reference.kind.rawValue):\(reference.id)"
            guard seen.insert(key).inserted, let note = notes[key] else { return }
            let drawn = attributed(note, number: context.noteNumbers[key] ?? "", context: context)
            if reference.kind == .footnote {
                footnotes.append((range.location, drawn))
            } else {
                endnotes.append(drawn)
            }
        }
        // Endnotes end the document, on its last page.
        return footnotes + endnotes.map { (max(0, text.length - 1), $0) }
    }

    /// A note as drawn: its number raised, then its text, formatted as it is in the document.
    public static func attributed(_ note: Note, number: String, context: RenderContext) -> NSAttributedString {
        let styleName = "\(note.kind.rawValue) text"
        let styleID = context.styles.styles.values.first { $0.kind == .paragraph && $0.name.lowercased() == styleName }?.id
        var style = context.styles.resolvedRunStyle(RunStyle(), paragraphStyleID: styleID)
        if styleID == nil { style.fontSize = 20 }
        var font = Typography.font(for: style, styles: context.styles)
        let color = context.defaultTextColor
        let result = NSMutableAttributedString()
        if note.paragraphs.isEmpty {
            result.append(NSAttributedString(string: " " + note.text, attributes: [.font: font, .foregroundColor: color]))
        } else {
            var context = context
            if let path = context.package.path(ofPartOfType: OOXML.notesType(note.kind)) {
                context.package = context.package.seen(fromPartAt: path)
            }
            result.append(formatted(note.paragraphs, context: context))
            if result.length > 0, let first = result.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont { font = first }
            if !result.string.hasPrefix(" ") { result.insert(NSAttributedString(string: " ", attributes: [.font: font]), at: 0) }
        }
        result.insert(NSAttributedString(string: number, attributes: [
            .font: font.withSize(font.pointSize * 0.7), .foregroundColor: color, .baselineOffset: font.pointSize * 0.35,
        ]), at: 0)
        return result
    }

    /// Paragraphs outside the body, a note's or a comment's, as text in their own formatting.
    public static func formatted(_ paragraphs: [Paragraph], context: RenderContext) -> NSAttributedString {
        let result = NSMutableAttributedString(
            attributedString: DocumentRenderer.render(paragraphs.map(Block.paragraph), context: context).string
        )
        while result.string.hasSuffix("\n") { result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1)) }
        // Set apart from the body: its lines keep no space above the first or below the last.
        if result.length > 0, let style = result.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
           let first = style.mutableCopy() as? NSMutableParagraphStyle {
            first.paragraphSpacingBefore = 0
            let range = (result.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            result.addAttribute(.paragraphStyle, value: first, range: range)
        }
        return result
    }
}

/// The document's sections as the layout needs them: where each ends in the
/// text, at its section break's paragraph mark, and its page setup.
public enum SectionLayout: Sendable {
    public static func spans(in text: NSAttributedString, final: PageSetup) -> [PageLayoutManager.SectionSpan] {
        var spans: [PageLayoutManager.SectionSpan] = []
        let string = text.string as NSString
        text.enumerateAttribute(.librettoParagraph, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let box = value as? ParagraphBox, let section = box.paragraph.section else { return }
            // The paragraph's mark: the last character of its range that ends a paragraph.
            let end = NSMaxRange(range) - 1
            guard end >= 0, end < string.length, string.character(at: end) == TextCharacters.paragraphBreakUnit,
                  spans.last?.end != end else { return }
            spans.append(PageLayoutManager.SectionSpan(end: end, setup: section))
        }
        return spans + [PageLayoutManager.SectionSpan(end: Int.max, setup: final)]
    }
}
#endif
