import Foundation

/// A table of contents as Word makes one: a `TOC` field whose result is a
/// paragraph per heading, in the `toc 1` to `toc 3` styles, each linking to
/// its heading's bookmark and ending in its page number after a dotted tab.
public enum TableOfContents: Sendable {
    public struct Entry: Equatable, Sendable {
        public var level: Int
        public var text: String
        public var bookmark: String

        public init(level: Int, text: String, bookmark: String) {
            self.level = level
            self.text = text
            self.bookmark = bookmark
        }
    }

    public static let code = "TOC \\o \"1-3\" \\h \\z \\u"

    /// The contents' paragraphs, page numbers by bookmark.
    public static func paragraphs(_ entries: [Entry], styles: inout StyleSheet, pages: [String: Int], width: Int, instruction: String = code, links: Bool = true, separator: String = "\t", omit: Set<Int> = []) -> [Block] {
        let listed = entries.isEmpty ? [Entry(level: 1, text: String(localized: "Contents.Empty", bundle: .engine), bookmark: "")] : entries
        return listed.enumerated().map { index, entry in
            var paragraph = Paragraph()
            paragraph.properties.styleID = styles.ensureContentsStyle(level: entry.level, width: width)
            var inlines: [Inline] = []
            let field = Fields.inlines(code: instruction, result: "", format: RunFormat())
            if index == 0 { inlines += field[0..<3] }
            let link = entry.bookmark.isEmpty || !links ? nil : Hyperlink(
                relationshipID: nil, anchor: entry.bookmark, url: nil,
                attributesXML: " w:anchor=\"\(XMLLite.escape(entry.bookmark))\" w:history=\"1\""
            )
            var entryInlines: [Inline] = [Inline(.text(entry.text))]
            if !entry.bookmark.isEmpty && !omit.contains(index) {
                entryInlines.append(separator == "\t" ? Inline(.tab) : Inline(.text(separator)))
                let page = pages[entry.bookmark].map(String.init) ?? "1"
                entryInlines += Fields.inlines(code: "PAGEREF \(entry.bookmark) \\h", result: page, format: RunFormat())
            }
            inlines += entryInlines.map { inline in
                var inline = inline
                inline.hyperlink = link
                return inline
            }
            if index == listed.count - 1 { inlines.append(field[4]) }
            paragraph.inlines = inlines
            return .paragraph(paragraph)
        }
    }

    struct Span {
        var range: ClosedRange<Int>
        var code: String
        var locked: Bool
        var begin: Int
        var end: Int
    }

    static func spans(in blocks: [Block]) -> [Span] {
        var result: [Span] = []
        var depth = 0, first = 0, begin = 0
        var instruction = "", locked = false, reading = false
        for (index, block) in blocks.enumerated() {
            guard case .paragraph(let paragraph) = block else { depth = 0; continue }
            for (offset, inline) in paragraph.inlines.enumerated() {
                switch Fields.part(of: inline) {
                case .begin?:
                    if depth == 0 {
                        first = index
                        begin = offset
                        instruction = ""
                        reading = true
                        locked = Fields.isLocked(inline)
                    } else if reading || Fields.isLocked(inline) { locked = true }
                    depth += 1
                case .code(let text)? where depth == 1 && reading: instruction += text
                case .separate? where depth == 1: reading = false
                case .end? where depth > 0:
                    depth -= 1
                    if depth == 0, let name = Fields.words(instruction).first?.uppercased(), ["TOC", "INDEX"].contains(name) {
                        result.append(Span(range: first...index, code: instruction.trimmed, locked: locked, begin: begin, end: offset))
                    }
                default: break
                }
            }
        }
        return result
    }

    private struct Options {
        var levels: ClosedRange<Int>?
        var styles: [String: Int] = [:]
        var sequence: String?
        var identifier: String?
        var entryLevels = 1...9
        var omit: ClosedRange<Int>?
        var separator = "\t"
        var links = false
        var outline = false

        init?(_ code: String) {
            let words = Fields.words(code)
            var index = 1
            func argument() -> String? {
                guard index < words.count, !words[index].hasPrefix("\\") else { return nil }
                defer { index += 1 }
                return words[index]
            }
            func range(_ text: String) -> ClosedRange<Int>? {
                let parts = text.split(separator: "-")
                guard parts.count == 2, let low = Int(parts[0]), let high = Int(parts[1]),
                      low >= 1, high <= 9, low <= high else { return nil }
                return low...high
            }
            while index < words.count {
                let flag = words[index].lowercased()
                index += 1
                switch flag {
                case "\\o":
                    guard let parsed = range(argument() ?? "1-9") else { return nil }
                    levels = parsed
                case "\\t":
                    guard let names = argument() else { return nil }
                    let pairs = names.split(whereSeparator: { $0 == "," || $0 == ";" }).map { String($0).trimmed }
                    guard !pairs.isEmpty, pairs.count.isMultiple(of: 2) else { return nil }
                    for n in stride(from: 0, to: pairs.count, by: 2) {
                        guard let level = Int(pairs[n + 1]), (1...9).contains(level) else { return nil }
                        styles[pairs[n].lowercased()] = level
                    }
                case "\\c":
                    guard let name = argument() else { return nil }
                    sequence = name.lowercased()
                case "\\f": identifier = argument()?.lowercased() ?? ""
                case "\\l":
                    guard let parsed = argument().flatMap(range) else { return nil }
                    entryLevels = parsed
                case "\\n":
                    guard let parsed = range(argument() ?? "1-9") else { return nil }
                    omit = parsed
                case "\\p": separator = argument() ?? "\t"
                case "\\h": links = true
                case "\\u": outline = true
                case "\\*":
                    guard argument()?.uppercased() == "MERGEFORMAT" else { return nil }
                case "\\z", "\\w", "\\x": break
                default: return nil
                }
            }
            if levels == nil && (outline || styles.isEmpty && identifier == nil && sequence == nil) { levels = 1...9 }
        }

        func matches(_ paragraph: Paragraph, sheet: StyleSheet) -> [(Int, String, Bool)] {
            let direct = paragraph.properties
            let text = paragraph.plainText.trimmed
            var level: Int?
            if let id = direct.styleID {
                level = styles[(sheet.styles[id]?.name ?? id).lowercased()] ?? styles[id.lowercased()]
            }
            if level == nil, let levels {
                var heading = sheet.headingLevel(ofStyle: direct.styleID)
                if outline, let value = direct.outlineLevel, (0...8).contains(value) { heading = value + 1 }
                if let heading, levels.contains(heading) { level = heading }
            }
            var entries: [(Int, String, Bool)] = []
            if sequence != nil || identifier != nil {
                for field in Fields.fields(in: paragraph.inlines) {
                    let words = Fields.words(field.code)
                    guard words.count >= 2 else { continue }
                    if words[0].uppercased() == "SEQ", sequence == words[1].lowercased() { level = 1 }
                    guard let identifier, words[0].uppercased() == "TC" else { continue }
                    let flags = words.dropFirst(2).map { $0.lowercased() }
                    func value(_ key: String) -> String? {
                        guard let n = flags.firstIndex(of: key), n + 1 < flags.count else { return nil }
                        return flags[n + 1]
                    }
                    guard identifier.isEmpty || identifier == (value("\\f") ?? "c"),
                          let itemLevel = Int(value("\\l") ?? "1"), entryLevels.contains(itemLevel) else { continue }
                    entries.append((itemLevel, words[1], flags.contains("\\n")))
                }
            }
            if let level, !text.isEmpty { entries.insert((level, text, false), at: 0) }
            return entries
        }
    }

    static func refresh(_ document: inout WordDocument, environment: FieldEnvironment) {
        let spans = spans(in: document.body)
        var excluded = Set(spans.flatMap { Array($0.range) })
        var wrapped: [Int: Span] = [:]
        for (index, block) in document.body.enumerated() {
            guard case .preserved(let kept) = block, kept.kind == .contentControl,
                  let field = self.spans(in: kept.content).first else { continue }
            wrapped[index] = field
            excluded.insert(index)
        }
        guard !excluded.isEmpty else { return }
        let markers = document.allParagraphs.flatMap(\.inlines).compactMap(BookmarkAnchors.marker)
        var used = Set(markers.map(\.id))
        var names = Set(markers.compactMap(\.name))
        var nextID = 1
        let width = Int(document.pageSetup.contentWidth * 20)
        func build(_ span: Span, in source: [Block]) -> [Block]? {
            guard !span.locked,
                  case .paragraph(let first) = source[span.range.lowerBound],
                  case .paragraph(let last) = source[span.range.upperBound],
                  span.begin == 0, span.end == last.inlines.count - 1,
                  source[span.range].dropLast().allSatisfy({ block in
                      guard case .paragraph(let p) = block else { return false }
                      return p.section == nil
                  }) else { return nil }
            if Fields.words(span.code).first?.uppercased() == "INDEX" {
                let paragraphs = document.body.enumerated().filter { !excluded.contains($0.offset) }.flatMap { $0.element.paragraphs }
                return IndexField.rows(span.code, paragraphs: paragraphs, environment: environment,
                                       styles: document.styles, previous: source[span.range])
            }
            guard let options = Options(span.code) else { return nil }
            var entries: [Entry] = [], pages: [String: Int] = [:], omit: Set<Int> = []
            for index in document.body.indices where !excluded.contains(index) {
                guard case .paragraph(var paragraph) = document.body[index] else { continue }
                let matches = options.matches(paragraph, sheet: document.styles)
                guard !matches.isEmpty else { continue }
                var name = paragraph.inlines.compactMap { BookmarkAnchors.marker($0)?.name }.first { $0.hasPrefix("_Toc") }
                if name == nil {
                    while used.contains(String(nextID)) || names.contains("_Toc\(nextID)") { nextID += 1 }
                    let bookmark = "_Toc\(nextID)"
                    name = bookmark
                    used.insert(String(nextID))
                    names.insert(bookmark)
                    paragraph.inlines.insert(BookmarkAnchors.start(id: String(nextID), name: bookmark), at: 0)
                    paragraph.inlines.append(BookmarkAnchors.end(id: String(nextID)))
                    document.body[index] = .paragraph(paragraph)
                }
                guard let name else { continue }
                pages[name] = environment.pageOfParagraph(paragraph.id) ?? environment.pageOfBookmark(name)
                for (level, text, hidden) in matches {
                    if hidden || options.omit?.contains(level) == true { omit.insert(entries.count) }
                    entries.append(Entry(level: level, text: text, bookmark: name))
                }
            }
            var result = paragraphs(entries, styles: &document.styles, pages: pages, width: width,
                                    instruction: span.code, links: options.links, separator: options.separator, omit: omit)
            for index in result.indices {
                guard case .paragraph(var paragraph) = result[index] else { continue }
                if index < span.range.count { paragraph.id = source[span.range.lowerBound + index].id }
                if index == 0 { paragraph.leadingXML = first.leadingXML }
                if index == result.count - 1 { paragraph.section = last.section }
                result[index] = .paragraph(paragraph)
            }
            return result
        }
        for (index, span) in wrapped.sorted(by: { $0.key < $1.key }) {
            guard case .preserved(var kept) = document.body[index],
                  let root = XMLLite.fragment(kept.xml, namespaces: DOCXPatcher.namespaceBindings(for: kept.xml)),
                  root.firstDescendant(atPath: "sdtPr/lock") == nil, root.firstDescendant(atPath: "sdtPr/dataBinding") == nil,
                  let content = root.firstChild(named: "sdtContent"), content.children.count == kept.content.count,
                  content.children.allSatisfy({ $0.name == "p" }), let rows = build(span, in: kept.content) else { continue }
            var writer = BodyWriter()
            for row in rows { writer.write(row) }
            let bindings = DOCXPatcher.namespaceBindings(for: kept.xml)
            guard let replacement = XMLLite.fragment("<w:sdtContent>\(writer.output)</w:sdtContent>", namespaces: bindings) else { continue }
            for child in content.children[span.range] { content.removeChild(child) }
            for (i, child) in replacement.children.enumerated() { content.insertChild(child, at: span.range.lowerBound + i) }
            guard let xml = XMLLite.serialize(root, inheritedNamespaces: bindings) else { continue }
            kept.xml = xml
            kept.content.replaceSubrange(span.range, with: rows)
            kept.displayText = kept.content.flatMap(\.paragraphs).map(\.plainText).joined(separator: "\n")
            document.body[index] = .preserved(kept)
        }
        var replacements: [(ClosedRange<Int>, [Block])] = []
        for span in spans {
            if let rows = build(span, in: document.body) { replacements.append((span.range, rows)) }
        }
        for (range, rows) in replacements.reversed() { document.body.replaceSubrange(range, with: rows) }
    }
}

private enum IndexField {
    struct Reference {
        var text: String
        var page: Int?
        var bold: Bool
        var italic: Bool
    }

    static func rows(_ code: String, paragraphs: [Paragraph], environment: FieldEnvironment,
                     styles: StyleSheet, previous: ArraySlice<Block>) -> [Block]? {
        let words = Fields.words(code)
        var separator = ", ", between = ", ", dash = "–", identifier = "i"
        var heading: String?
        var letters: ClosedRange<String>?
        var bookmark: String?
        var i = 1
        while i < words.count {
            guard i + 1 < words.count else { return nil }
            let argument = words[i + 1]
            switch words[i].lowercased() {
            case "\\e": separator = argument
            case "\\l": between = argument
            case "\\g": dash = argument
            case "\\f": identifier = argument.lowercased()
            case "\\h": heading = argument
            case "\\b": bookmark = argument
            case "\\p":
                let bounds = argument.uppercased().split(separator: "-").map { String($0).trimmed }
                guard bounds.count == 2, bounds.allSatisfy({ $0.count == 1 }), bounds[0] <= bounds[1] else { return nil }
                letters = bounds[0]...bounds[1]
            case "\\c", "\\z": break
            case "\\*" where argument.uppercased() == "MERGEFORMAT": break
            default: return nil
            }
            i += 2
        }
        var starts: [String: String] = [:], ends: [String: Int] = [:]
        for paragraph in paragraphs {
            for inline in paragraph.inlines {
                guard let marker = BookmarkAnchors.marker(inline) else { continue }
                if let name = marker.name { starts[marker.id] = name }
                else if let name = starts[marker.id] { ends[name] = environment.pageOfParagraph(paragraph.id) }
            }
        }
        var entries: [String: [Reference]] = [:]
        var active: String?
        for paragraph in paragraphs {
            var position = 0
            func scan(to end: Int) {
                guard let bookmark, end > position else { return }
                for inline in paragraph.inlines[position..<end] {
                    guard let marker = BookmarkAnchors.marker(inline) else { continue }
                    if marker.name == bookmark { active = marker.id }
                    else if marker.name == nil && active == marker.id { active = nil }
                }
                position = end
            }
            for field in Fields.fields(in: paragraph.inlines) {
                scan(to: field.begin)
                guard bookmark == nil || active != nil else { continue }
                let parts = Fields.words(field.code)
                guard parts.count >= 2, parts[0].uppercased() == "XE", !parts[1].isEmpty else { continue }
                let flags = parts.dropFirst(2).map { $0.lowercased() }
                func argument(_ flag: String) -> String? {
                    guard let i = flags.firstIndex(of: flag), i + 3 < parts.count else { return nil }
                    return parts[i + 3]
                }
                guard (argument("\\f") ?? "i").lowercased() == identifier else { continue }
                let page: Int?
                let text: String
                if let crossReference = argument("\\t") {
                    text = crossReference
                    page = nil
                } else if let name = argument("\\r") {
                    guard let start = environment.pageOfBookmark(name), let end = ends[name] else { return nil }
                    page = start
                    text = start == end ? String(start) : "\(start)\(dash)\(end)"
                } else {
                    guard let number = environment.pageOfParagraph(paragraph.id) else { return nil }
                    page = number
                    text = String(number)
                }
                let levels = parts[1].split(separator: ":").map { String($0).trimmed }
                guard !levels.isEmpty, levels.count <= 9 else { return nil }
                if let letters, !letters.contains(levels[0].prefix(1).uppercased()) { continue }
                for count in 1..<levels.count {
                    let parent = levels.prefix(count).joined(separator: ":")
                    if entries[parent] == nil { entries[parent] = [] }
                }
                let key = levels.joined(separator: ":")
                if entries[key]?.contains(where: { $0.text == text }) == true { continue }
                entries[key, default: []].append(Reference(text: text, page: page, bold: flags.contains("\\b"), italic: flags.contains("\\i")))
            }
            scan(to: paragraph.inlines.count)
        }
        guard !entries.isEmpty, case .paragraph(let first) = previous.first, case .paragraph(let last) = previous.last else { return nil }
        let field = Fields.inlines(code: code, result: "", format: RunFormat())
        let keys = entries.keys.sorted { left, right in
            let a = left.split(separator: ":"), b = right.split(separator: ":")
            for (x, y) in zip(a, b) where x != y {
                return String(x).localizedStandardCompare(String(y)) == .orderedAscending
            }
            return a.count < b.count
        }
        var lines: [(key: String, heading: Bool)] = []
        var initial = ""
        for key in keys {
            let letter = key.prefix(1).uppercased()
            if let heading, initial != letter {
                initial = letter
                lines.append((heading.replacingOccurrences(of: "A", with: letter), true))
            }
            lines.append((key, false))
        }
        return lines.enumerated().map { index, line in
            let levels = line.key.split(separator: ":")
            var p = Paragraph()
            if index < previous.count { p.id = previous[previous.startIndex + index].id }
            let name = line.heading ? "index heading" : "index \(levels.count)"
            p.properties.styleID = styles.styles.values.first { $0.kind == .paragraph && $0.name.lowercased() == name }?.id
            if p.properties.styleID == nil && levels.count > 1 { p.properties.indentLeft = (levels.count - 1) * 220 }
            if index == 0 {
                p.leadingXML = first.leadingXML
                p.inlines += field.prefix(3)
            }
            p.inlines.append(Inline(.text(line.heading ? line.key : String(levels.last ?? ""))))
            let refs = (line.heading ? [] : entries[line.key] ?? []).sorted { ($0.page ?? Int.max) < ($1.page ?? Int.max) }
            for (offset, reference) in refs.enumerated() {
                p.inlines.append(Inline(.text(offset == 0 ? separator : between)))
                var format = RunFormat()
                if reference.bold { format.style.isBold = true }
                if reference.italic { format.style.isItalic = true }
                p.inlines.append(Inline(.text(reference.text), format: format))
            }
            if index == lines.count - 1 {
                p.inlines.append(field[4])
                p.section = last.section
            }
            return .paragraph(p)
        }
    }
}
