import Foundation

/// Where comments sit in the editor's text, read from the markers that
/// bound them: `w:commentRangeStart` before the first character,
/// `w:commentRangeEnd` and the run holding `w:commentReference` after the last.
public enum CommentAnchors: Sendable {
    nonisolated(unsafe) private static let pattern = #/^<(?:[\w.\-]+:)?(commentRangeStart|commentRangeEnd|commentReference)\b[^>]*?\s(?:[\w.\-]+:)?id="([^"]*)"/#

    /// Which comment marker an inline is, and the comment it belongs to.
    public static func marker(_ inline: Inline) -> (kind: String, id: String)? {
        switch inline.content {
        case .runChild(let xml, _), .paragraphChild(let xml, _):
            guard let match = xml.firstMatch(of: pattern) else { return nil }
            return (String(match.output.1), String(match.output.2))
        default:
            return nil
        }
    }

    #if canImport(UIKit) || canImport(AppKit)
    /// Each comment's range of text, by comment ID.
    public static func ranges(in text: NSAttributedString, trailing: [Inline]) -> [String: NSRange] {
        var starts: [String: Int] = [:]
        var result: [String: NSRange] = [:]
        func visit(_ markers: [Inline], at location: Int) {
            for inline in markers {
                guard let (kind, id) = marker(inline) else { continue }
                if kind == "commentRangeStart" {
                    starts[id] = location
                } else if kind == "commentRangeEnd", let start = starts[id] {
                    result[id] = NSRange(location: start, length: max(0, location - start))
                }
            }
        }
        text.enumerateAttribute(.librettoMarkers, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let box = value as? MarkersBox else { return }
            visit(box.markers, at: range.location)
        }
        visit(trailing, at: text.length)
        return result
    }
    #endif

    public static func start(_ id: String) -> Inline {
        Inline(.paragraphChild(xml: "<w:commentRangeStart w:id=\"\(XMLLite.escape(id))\"/>", display: nil))
    }

    /// The end of a comment's range, and the reference that ties the comment to it.
    public static func end(_ id: String, referenceStyleID: String?) -> [Inline] {
        var format = RunFormat()
        format.style.characterStyleID = referenceStyleID
        return [
            Inline(.paragraphChild(xml: "<w:commentRangeEnd w:id=\"\(XMLLite.escape(id))\"/>", display: nil)),
            Inline(.runChild(xml: "<w:commentReference w:id=\"\(XMLLite.escape(id))\"/>", display: nil), format: format),
        ]
    }
}

/// Where bookmarks are in the editor's text, read from the `w:bookmarkStart`
/// and `w:bookmarkEnd` markers that bound them.
public enum BookmarkAnchors: Sendable {
    nonisolated(unsafe) private static let startPattern = #/^<(?:[\w.\-]+:)?bookmarkStart\b[^>]*?\s(?:[\w.\-]+:)?id="([^"]*)"/#
    nonisolated(unsafe) private static let endPattern = #/^<(?:[\w.\-]+:)?bookmarkEnd\b[^>]*?\s(?:[\w.\-]+:)?id="([^"]*)"/#
    nonisolated(unsafe) private static let namePattern = #/\s(?:[\w.\-]+:)?name="([^"]*)"/#

    /// Which bookmark marker an inline is: its ID, and for a start, the bookmark's name.
    public static func marker(_ inline: Inline) -> (isStart: Bool, id: String, name: String?)? {
        guard case .paragraphChild(let xml, _) = inline.content else { return nil }
        if let match = xml.firstMatch(of: startPattern) {
            let name = xml.firstMatch(of: namePattern).map { XMLLite.unescape(String($0.output.1)) }
            return (true, String(match.output.1), name)
        }
        if let match = xml.firstMatch(of: endPattern) { return (false, String(match.output.1), nil) }
        return nil
    }

    #if canImport(UIKit) || canImport(AppKit)
    /// Each bookmark's range of text, by name.
    public static func ranges(in text: NSAttributedString, trailing: [Inline]) -> [String: NSRange] {
        var starts: [String: (name: String, location: Int)] = [:]
        var result: [String: NSRange] = [:]
        func visit(_ markers: [Inline], at location: Int) {
            for inline in markers {
                guard let marker = marker(inline) else { continue }
                if marker.isStart, let name = marker.name {
                    starts[marker.id] = (name, location)
                    result[name] = NSRange(location: location, length: 0)
                } else if !marker.isStart, let start = starts[marker.id] {
                    result[start.name] = NSRange(location: start.location, length: max(0, location - start.location))
                }
            }
        }
        text.enumerateAttribute(.librettoMarkers, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let box = value as? MarkersBox else { return }
            visit(box.markers, at: range.location)
        }
        visit(trailing, at: text.length)
        return result
    }
    #endif

    /// Bookmark names across a document's blocks, in reading order.
    public static func names(in blocks: [Block]) -> [String] {
        blocks.flatMap(\.paragraphs).flatMap(\.inlines).compactMap { marker($0)?.name }
    }

    public static func start(id: String, name: String) -> Inline {
        Inline(.paragraphChild(xml: "<w:bookmarkStart w:id=\"\(id)\" w:name=\"\(XMLLite.escape(name))\"/>", display: nil))
    }

    public static func end(id: String) -> Inline {
        Inline(.paragraphChild(xml: "<w:bookmarkEnd w:id=\"\(id)\"/>", display: nil))
    }

    public static func destination<T>(_ name: String, in targets: [String: T]) -> T? {
        targets[name] ?? targets.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Whether Word made it for its own use: a table of contents' heading, a cross-reference's target, where it left off.
    public static func isHidden(_ name: String) -> Bool { name.hasPrefix("_") }

    /// A name Word accepts: a letter first, then letters, digits and underscores, forty at most.
    public static func validName(_ name: String) -> String {
        var result = String(name.map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(40))
        // Word's own hidden ones start with an underscore; the rest, with a letter.
        if let first = result.first, !first.isLetter, !(first == "_" && name.hasPrefix("_")) {
            result = "B" + result.dropFirst()
        }
        return result.isEmpty ? "Bookmark" : result
    }
}
