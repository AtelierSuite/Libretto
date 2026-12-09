import Foundation

/// Formatted paragraphs edited as plain text, a line each: what is typed
/// takes the formatting of the text it is typed after, and the rest keeps its own.
public enum FormattedText: Sendable {
    private enum Piece {
        case character(Character, Inline)
        case atom(Inline, String)
        case paragraphBreak(Paragraph)

        var text: String {
            switch self {
            case .character(let character, _): return String(character)
            case .atom(_, let text): return text
            case .paragraphBreak: return "\n"
            }
        }
    }

    private static func pieces(of paragraphs: [Paragraph]) -> [Piece] {
        var pieces: [Piece] = []
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { pieces.append(.paragraphBreak(paragraph)) }
            for inline in paragraph.inlines {
                if let revision = inline.revision, !revision.kind.adds {
                    pieces.append(.atom(inline, ""))
                } else if case .text(let text) = inline.content {
                    pieces += text.map { .character($0, inline) }
                } else {
                    pieces.append(.atom(inline, inline.plainText.replacingOccurrences(of: "\u{2028}", with: "\n")))
                }
            }
        }
        return pieces
    }

    /// The paragraphs' text as it is edited. A note's starts after the space that follows its number.
    public static func plainText(of paragraphs: [Paragraph], skipsLeadingSpace: Bool = false) -> String {
        let text = pieces(of: paragraphs).map(\.text).joined()
        return skipsLeadingSpace && text.hasPrefix(" ") ? String(text.dropFirst()) : text
    }

    /// `paragraphs`, which read `old`, changed to read `new`; `nil` if they do not read `old`,
    /// or the change cuts through something kept whole.
    public static func retext(
        _ paragraphs: [Paragraph], from old: String, to new: String, skipsLeadingSpace: Bool = false
    ) -> [Paragraph]? {
        guard let first = paragraphs.first else { return nil }
        let pieces = pieces(of: paragraphs)
        let flat = pieces.map(\.text).joined()
        let skipped = skipsLeadingSpace && flat.hasPrefix(" ") ? 1 : 0
        guard String(flat.dropFirst(skipped)) == old else { return nil }

        let oldCharacters = Array(old), newCharacters = Array(new)
        let shorter = min(oldCharacters.count, newCharacters.count)
        var prefix = 0
        while prefix < shorter, oldCharacters[prefix] == newCharacters[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix,
              oldCharacters[oldCharacters.count - 1 - suffix] == newCharacters[newCharacters.count - 1 - suffix] {
            suffix += 1
        }
        let start = prefix + skipped
        let end = oldCharacters.count - suffix + skipped
        let inserted = newCharacters[prefix..<(newCharacters.count - suffix)]

        var result: [Piece] = []
        var didInsert = false
        func insert(before index: Int) {
            didInsert = true
            guard !inserted.isEmpty else { return }
            var current = first
            var before: Inline?
            for piece in result {
                switch piece {
                case .paragraphBreak(let paragraph): current = paragraph; before = nil
                case .character(_, let inline): before = inline
                case .atom: continue
                }
            }
            var after: Inline?
            search: for piece in pieces[index...] {
                switch piece {
                case .paragraphBreak: break search
                case .character(_, let inline): after = inline; break search
                case .atom: continue
                }
            }
            var template = before ?? after ?? Inline(.text(""))
            if template.hyperlink != after?.hyperlink || before == nil { template.hyperlink = before == nil ? after?.hyperlink : nil }
            template.revision = nil
            template.displayRuns = nil
            for character in inserted {
                switch character {
                case "\n":
                    var paragraph = current
                    paragraph.id = UUID()
                    paragraph.inlines = []
                    paragraph.originalInlines = nil
                    paragraph.originalXML = nil
                    paragraph.attributesXML = ""
                    paragraph.leadingXML = []
                    paragraph.section = nil
                    paragraph.markRevision = nil
                    paragraph.originalMarkRevision = nil
                    result.append(.paragraphBreak(paragraph))
                case "\t":
                    result.append(.atom(Inline(.tab, format: template.format, hyperlink: template.hyperlink), "\t"))
                default:
                    result.append(.character(character, template))
                }
            }
        }

        var position = 0
        for (index, piece) in pieces.enumerated() {
            let length = piece.text.count
            defer { position += length }
            if length == 0 || position + length <= start {
                result.append(piece)
            } else if position >= end {
                if !didInsert { insert(before: index) }
                result.append(piece)
            } else {
                guard position >= start, position + length <= end else { return nil }
                if !didInsert { insert(before: index) }
            }
        }
        if !didInsert { insert(before: pieces.count) }

        var output: [Paragraph] = []
        var current = first
        current.inlines = []
        for piece in result {
            switch piece {
            case .paragraphBreak(let paragraph):
                output.append(current)
                current = paragraph
                current.inlines = []
            case .atom(let inline, _):
                current.inlines.append(inline)
            case .character(let character, let template):
                if let last = current.inlines.last, case .text(let text) = last.content, last.format == template.format,
                   last.hyperlink == template.hyperlink, last.revision == template.revision {
                    current.inlines[current.inlines.count - 1].content = .text(text + String(character))
                } else {
                    current.inlines.append(Inline(
                        .text(String(character)), format: template.format, hyperlink: template.hyperlink,
                        revision: template.revision
                    ))
                }
            }
        }
        output.append(current)
        return output
    }
}

#if canImport(UIKit) || canImport(AppKit)
extension FormattedText {
    /// The paragraphs as a list shows them, in its own font: bold, italic, struck through and linked where they are.
    public static func attributed(_ paragraphs: [Paragraph], styles: StyleSheet) -> AttributedString {
        var result = AttributedString()
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { result += AttributedString("\n") }
            for inline in paragraph.inlines {
                if let revision = inline.revision, !revision.kind.adds { continue }
                let text = inline.plainText.replacingOccurrences(of: "\u{2028}", with: "\n")
                guard !text.isEmpty else { continue }
                var piece = AttributedString(text)
                let style = styles.resolvedRunStyle(inline.format.style, paragraphStyleID: nil)
                var intent: InlinePresentationIntent = []
                if style.isBold == true { intent.insert(.stronglyEmphasized) }
                if style.isItalic == true { intent.insert(.emphasized) }
                if style.isStruckThrough == true { intent.insert(.strikethrough) }
                if !intent.isEmpty { piece.inlinePresentationIntent = intent }
                if let url = inline.hyperlink?.url { piece.link = url }
                result += piece
            }
        }
        return result
    }
}

extension Comment {
    /// The comment's text with the emphasis and links it has in the document.
    public func formattedText(styles: StyleSheet) -> AttributedString {
        paragraphs.isEmpty ? AttributedString(text) : FormattedText.attributed(paragraphs, styles: styles)
    }
}
#endif
