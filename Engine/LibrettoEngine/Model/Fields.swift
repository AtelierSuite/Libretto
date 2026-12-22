import Foundation

/// What updating fields needs to know that the document itself does not say:
/// where things fall on the pages, and how many there are.
public struct FieldEnvironment {
    /// The page number, from one, a paragraph is on.
    public var pageOfParagraph: (Paragraph.ID) -> Int? = { _ in nil }
    /// The page number a bookmark starts on.
    public var pageOfBookmark: (String) -> Int? = { _ in nil }
    public var properties: [String: String] = [:]
    var paragraphOrder: [UUID: Int] = [:]
    var bookmarkOrder: [String: Int] = [:]
    var referenceNumber: (String, UUID, String, Bool) -> String? = { _, _, _, _ in nil }
    var bookmarkNotes: [String: String] = [:]
    var styleReference: (String, UUID, Bool) -> String? = { _, _, _ in nil }
    public var pageCount = 1
    public var now = Date()
    public var wordCount = 0
    /// Characters, spaces aside, as Word's `NUMCHARS` counts them.
    public var characterCount = 0
    /// The file's name, with its extension.
    public var fileName: String?
    /// What a page number field with no format of its own shows, where every paragraph is on one
    /// page, as a header's are: the number as its section formats it.
    public var pageNumberText: String?
    public var sectionPageCount: Int?
    var marginTemplate = false
    var tableReference: FieldFormula.Reference?

    public init(
        pageOfParagraph: @escaping (Paragraph.ID) -> Int? = { _ in nil },
        pageOfBookmark: @escaping (String) -> Int? = { _ in nil },
        pageCount: Int = 1,
        now: Date = Date(),
        wordCount: Int = 0,
        characterCount: Int = 0,
        fileName: String? = nil
    ) {
        self.pageOfParagraph = pageOfParagraph
        self.pageOfBookmark = pageOfBookmark
        self.pageCount = pageCount
        self.now = now
        self.wordCount = wordCount
        self.characterCount = characterCount
        self.fileName = fileName
    }
}

/// Fields: Word's `w:fldChar` begin, code, separator, result and end, and
/// working out a field's result afresh.
public enum Fields: Sendable {
    /// A field within one paragraph: where its parts are among the inlines.
    public struct Located: Sendable {
        public var begin: Int
        public var separator: Int?
        public var end: Int
        public var code: String

        public init(begin: Int, separator: Int? = nil, end: Int, code: String) {
            self.begin = begin
            self.separator = separator
            self.end = end
            self.code = code
        }
    }

    public enum Part { case begin, separate, end, code(String) }

    nonisolated(unsafe) private static let charType = #/fldCharType="(begin|separate|end)"/#
    nonisolated(unsafe) private static let instruction = #/^<(?:[\w.\-]+:)?instrText\b[^>]*>(.*)</(?:[\w.\-]+:)?instrText>$/#

    public static func part(of inline: Inline) -> Part? {
        guard case .runChild(let xml, _) = inline.content else { return nil }
        if let match = xml.firstMatch(of: charType) {
            switch match.output.1 {
            case "begin": return .begin
            case "separate": return .separate
            default: return .end
            }
        }
        if let match = xml.firstMatch(of: instruction) { return .code(XMLLite.unescape(String(match.output.1))) }
        if xml.contains("instrText") { return .code("") }
        return nil
    }

    /// The outermost fields a paragraph holds whole.
    public static func fields(in inlines: [Inline]) -> [Located] {
        var result: [Located] = []
        var stack: [(begin: Int, separator: Int?, code: String)] = []
        for (index, inline) in inlines.enumerated() {
            switch part(of: inline) {
            case .begin?: stack.append((index, nil, ""))
            case .code(let text)?:
                if !stack.isEmpty, stack[stack.count - 1].separator == nil { stack[stack.count - 1].code += text }
            case .separate?:
                if !stack.isEmpty, stack[stack.count - 1].separator == nil { stack[stack.count - 1].separator = index }
            case .end?:
                guard let field = stack.popLast() else { continue }
                if stack.isEmpty { result.append(Located(begin: field.begin, separator: field.separator, end: index, code: field.code)) }
            case nil: continue
            }
        }
        return result
    }

    /// A field's code split into words, quoted ones kept whole.
    public static func words(_ code: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        for character in code {
            if character == "\"" {
                quoted.toggle()
                if !quoted { words.append(current); current = "" }
            } else if character.isWhitespace, !quoted {
                if !current.isEmpty { words.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    static func hyperlink(_ code: String) -> Hyperlink? {
        let parts = words(code)
        guard parts.first?.uppercased() == "HYPERLINK" else { return nil }
        var target: String?, anchor: String?
        var i = 1
        while i < parts.count {
            let word = parts[i]
            i += 1
            switch word.lowercased() {
            case "\\l", "\\o", "\\t", "\\*":
                guard i < parts.count else { return nil }
                if word.lowercased() == "\\l" { anchor = parts[i] }
                i += 1
            case "\\n", "\\m": continue
            default:
                guard target == nil, !word.hasPrefix("\\") else { return nil }
                target = word
            }
        }
        var link = Hyperlink(attributesXML: "")
        link.isFieldResult = true
        if let target, !target.isEmpty, !target.hasPrefix("#") {
            guard var components = URLComponents(string: target), let scheme = components.scheme?.lowercased(),
                  (["https", "http"].contains(scheme) && components.host?.isEmpty == false)
                    || (scheme == "mailto" && !components.path.isEmpty) else { return nil }
            if let anchor { components.fragment = anchor }
            guard let url = components.url else { return nil }
            link.url = url
        } else {
            guard let name = anchor ?? target.map({ String($0.dropFirst()) }), !name.isEmpty else { return nil }
            link.anchor = name
        }
        return link
    }

    static func hiddenResult(_ value: String) -> InlineContent {
        .runChild(xml: "<w:t xml:space=\"preserve\">\(XMLLite.escape(value))</w:t>", display: nil)
    }

    static func hideInstructionResults(_ inlines: inout [Inline], field: Located) {
        var depth = 0
        for i in (field.begin + 1)..<(field.separator ?? field.end) {
            switch part(of: inlines[i]) {
            case .begin?: depth += 1
            case .end?: depth -= 1
            default:
                if depth > 0, case .text(let value) = inlines[i].content {
                    inlines[i].content = hiddenResult(value)
                }
            }
        }
    }

    private static func nestedResult(
        _ source: [Inline], field: Located, depth: Int, evaluate: ([String]) -> String?
    ) -> (value: String, code: [Inline])? {
        guard depth < 24 else { return nil }
        let instructions = Array(source[(field.begin + 1)..<(field.separator ?? field.end)])
        let children = fields(in: instructions)
        guard !children.isEmpty else {
            guard let value = evaluate(words(field.code)) else { return nil }
            return (value, instructions)
        }
        var cursor = 0, expanded = "", code: [Inline] = []
        var quoted = false
        let formula = field.code.trimmed.hasPrefix("=")
        func appendLiteral(until end: Int) {
            for inline in instructions[cursor..<end] {
                code.append(inline)
                if case .code(let text)? = part(of: inline) {
                    expanded += text
                    for character in text where character == "\"" { quoted.toggle() }
                }
            }
        }
        for child in children {
            appendLiteral(until: child.begin)
            let value: String
            if isLocked(instructions[child.begin]) {
                guard let separator = child.separator else { return nil }
                var cached = ""
                for inline in instructions[(separator + 1)..<child.end] {
                    switch inline.content {
                    case .text(let text): cached += text
                    case .runChild(let xml, _):
                        guard let node = XMLLite.fragment(xml, namespaces: DOCXPatcher.namespaceBindings(for: xml)),
                              node.name == "t" else { return nil }
                        cached += node.text
                    default: return nil
                    }
                }
                value = cached
                code += instructions[child.begin...child.end]
            } else {
                guard let evaluated = nestedResult(instructions, field: child, depth: depth + 1, evaluate: evaluate) else { return nil }
                value = evaluated.value
                code.append(instructions[child.begin])
                code += evaluated.code
                let separator = child.separator.map { instructions[$0] }
                    ?? Inline(.runChild(xml: "<w:fldChar w:fldCharType=\"separate\"/>", display: nil))
                code.append(separator)
                let format = child.separator.flatMap { $0 + 1 < child.end ? instructions[$0 + 1].format : nil }
                code.append(Inline(hiddenResult(value), format: format ?? separator.format))
                code.append(instructions[child.end])
            }
            guard !value.contains("\""), !value.hasPrefix("\\"), value.utf8.count <= 65536 else { return nil }
            if !quoted && !formula {
                expanded += "\"\(value)\""
            } else { expanded += value }
            guard expanded.utf8.count <= 65536 else { return nil }
            cursor = child.end + 1
        }
        appendLiteral(until: instructions.count)
        guard let value = evaluate(words(expanded)) else { return nil }
        return (value, code)
    }

    // MARK: - Updating

    /// The blocks with every field Libretto can work out given its result afresh.
    public static func update(_ blocks: [Block], environment: FieldEnvironment) -> [Block] {
        let bookmarks = bookmarkTexts(in: blocks)
        var sequences: [String: Int] = [:]
        // A paragraph that carries a section's setup ends that section.
        var section = 1
        func update(_ blocks: [Block], environment: FieldEnvironment) -> [Block] {
            let contents = Set(TableOfContents.spans(in: blocks).flatMap { Array($0.range) })
            return blocks.enumerated().map { index, block in
                switch block {
                case .paragraph(var paragraph):
                    let before = paragraph.inlines
                    var updated = paragraph.inlines
                    // Each result put in moves the later fields' parts along by its change in length.
                    var offset = 0
                    defer { if paragraph.section != nil { section += 1 } }
                    guard !contents.contains(index) else { return block }
                    for field in fields(in: before) where !isLocked(before[field.begin]) {
                        let codeRange = (field.begin + 1)..<(field.separator ?? field.end)
                        let begin = field.begin + offset
                        let result: String
                        if before[codeRange].contains(where: { part(of: $0) == .begin }) {
                            var counters = sequences
                            guard let evaluated = nestedResult(before, field: field, depth: 0, evaluate: {
                                self.result(of: $0, paragraph: paragraph, section: section, environment: environment,
                                            bookmarks: bookmarks, sequences: &counters)
                            }) else { continue }
                            sequences = counters
                            result = evaluated.value
                            updated.replaceSubrange((begin + 1)..<(begin + 1 + codeRange.count), with: evaluated.code)
                            offset += evaluated.code.count - codeRange.count
                        } else {
                            guard let value = self.result(of: words(field.code), paragraph: paragraph, section: section,
                                                         environment: environment, bookmarks: bookmarks, sequences: &sequences) else { continue }
                            result = value
                        }
                        let end = field.end + offset
                        let separator = field.separator.map { $0 + offset }
                        let format = separator.flatMap { index in
                            updated[(index + 1)..<end].first { if case .text = $0.content { return true } else { return false } }?.format
                        } ?? updated[begin].format
                        let replacement = result.isEmpty ? [] : [Inline(.text(result), format: format, hyperlink: updated[begin].hyperlink)]
                        if let separator {
                            updated.replaceSubrange((separator + 1)..<end, with: replacement)
                            offset += replacement.count - (end - separator - 1)
                        } else {
                            let separate = Inline(.runChild(xml: "<w:fldChar w:fldCharType=\"separate\"/>", display: nil),
                                                  format: updated[begin].format)
                            updated.insert(contentsOf: [separate] + replacement, at: end)
                            offset += 1 + replacement.count
                        }
                    }
                    if updated != before {
                        paragraph.inlines = updated
                    }
                    return .paragraph(paragraph)
                case .table(var table):
                    let formulas = TableFormulas(table, bookmarks: bookmarks)
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            var local = environment
                            local.tableReference = formulas.reference(row: row, cell: cell)
                            table.rows[row].cells[cell].blocks = update(table.rows[row].cells[cell].blocks, environment: local)
                        }
                    }
                    return .table(table)
                case .preserved:
                    return block
                }
            }
        }
        return update(blocks, environment: environment)
    }

    /// Whether a field's begin is marked `w:fldLock`, which keeps its result as it is.
    static func isLocked(_ begin: Inline) -> Bool {
        guard case .runChild(let xml, _) = begin.content,
              let match = xml.firstMatch(of: #/fldLock="(\w+)"/#) else { return false }
        return ["1", "true", "on"].contains(match.output.1.lowercased())
    }

    /// A field's result, if it is one Libretto works out.
    public static func result(
        of words: [String], paragraph: Paragraph, section: Int = 1, environment: FieldEnvironment,
        bookmarks: [String: String], sequences: inout [String: Int]
    ) -> String? {
        guard let result = unformattedResult(
            of: words, paragraph: paragraph, section: section, environment: environment, bookmarks: bookmarks, sequences: &sequences
        ) else { return nil }
        let switches = words.dropFirst()
        var output = result
        if let index = switches.firstIndex(of: "\\#"), index + 1 < switches.endIndex {
            guard let formatted = numericPicture(result, picture: switches[index + 1]) else { return nil }
            output = formatted
        }
        for index in switches.indices where switches[index] == "\\*" && index + 1 < switches.endIndex {
            let format = switches[index + 1]
            if ["ordinal", "ordtext", "cardtext", "roman", "alphabetic"].contains(format.lowercased()),
               let value = Int(output), (1...999_999).contains(value) {
                output = number(value, format)
            }
            output = text(output, format)
        }
        return output
    }

    private static func unformattedResult(
        of words: [String], paragraph: Paragraph, section: Int, environment: FieldEnvironment,
        bookmarks: [String: String], sequences: inout [String: Int]
    ) -> String? {
        guard let type = words.first?.uppercased() else { return nil }
        let switches = Array(words.dropFirst())
        func value(after flag: String) -> String? {
            guard let index = switches.firstIndex(where: { $0.lowercased() == flag.lowercased() }), index + 1 < switches.count else { return nil }
            return switches[index + 1]
        }
        let format = value(after: "\\*")
        if type.hasPrefix("=") {
            let expression = words.prefix { !$0.hasPrefix("\\") }.joined(separator: " ").dropFirst()
            return FieldFormula.evaluate(String(expression), bookmarks: bookmarks, reference: environment.tableReference)
        }
        switch type {
        case "IF":
            return conditional(switches)
        case "PAGE":
            if environment.marginTemplate { return HeaderFooterText.pageNumberPlaceholder }
            if format == nil, let text = environment.pageNumberText { return text }
            return environment.pageOfParagraph(paragraph.id).map { number($0, format) }
        case "NUMPAGES":
            if environment.marginTemplate { return HeaderFooterText.pageCountPlaceholder }
            return number(environment.pageCount, format)
        case "SECTIONPAGES":
            if environment.marginTemplate { return "{SECTIONPAGES}" }
            return number(environment.sectionPageCount ?? environment.pageCount, format)
        case "DATE", "TIME", "CREATEDATE", "SAVEDATE", "PRINTDATE":
            let picture = value(after: "\\@") ?? (type == "TIME" ? "h:mm am/pm" : "M/d/yyyy")
            if type == "DATE" || type == "TIME" { return date(environment.now, picture: picture) }
            let key = type == "CREATEDATE" ? "CREATED" : type == "SAVEDATE" ? "MODIFIED" : "LASTPRINTED"
            guard let stamp = environment.properties[key].flatMap(PropertyDate.init) else { return nil }
            return date(stamp.date, picture: picture)
        case "SEQ":
            guard let name = switches.first else { return nil }
            if let reset = value(after: "\\r").flatMap({ Int($0) }) {
                sequences[name] = reset
            } else if !switches.contains(where: { $0.lowercased() == "\\c" }) {
                guard sequences[name] != Int.max else { return nil }
                sequences[name, default: 0] += 1
            }
            if switches.contains(where: { $0.lowercased() == "\\h" }) { return "" }
            return number(sequences[name] ?? 1, format)
        case "STYLEREF":
            guard let style = switches.first else { return nil }
            return environment.styleReference(style, paragraph.id, switches.contains("\\l"))
        case "REF", "NOTEREF":
            guard let name = switches.first else { return nil }
            let flags = switches.dropFirst().map { $0.lowercased() }
            var position: String?
            if flags.contains("\\p"), let target = environment.bookmarkOrder[name], let here = environment.paragraphOrder[paragraph.id],
               target != here {
                position = target < here ? String(localized: "Fields.Above", bundle: .engine) : String(localized: "Fields.Below", bundle: .engine)
            }
            if type == "NOTEREF" { return position ?? environment.bookmarkNotes[name] }
            if let mode = flags.first(where: { ["\\n", "\\r", "\\w"].contains($0) }) {
                guard let label = environment.referenceNumber(name, paragraph.id, mode, flags.contains("\\t")) else { return nil }
                return position.map { label + " " + $0 } ?? label
            }
            if let position { return position }
            return bookmarks[name]
        case "PAGEREF":
            guard let name = switches.first else { return nil }
            return environment.pageOfBookmark(name).map { number($0, format) }
        case "SECTION":
            return number(section, format)
        case "NUMWORDS":
            return number(environment.wordCount, format)
        case "NUMCHARS":
            return number(environment.characterCount, format)
        case "AUTHOR", "TITLE", "SUBJECT", "KEYWORDS", "COMMENTS", "LASTSAVEDBY", "REVNUM":
            guard switches.isEmpty || switches.first?.hasPrefix("\\") == true else { return nil }
            return environment.properties[type]
        case "DOCPROPERTY":
            guard let name = switches.first, let property = environment.properties[name.uppercased()] else { return nil }
            if let picture = value(after: "\\@"), let stamp = PropertyDate(property) {
                return date(stamp.date, picture: picture, timeZone: stamp.zone)
            }
            return property
        case "QUOTE":
            guard let literal = switches.first, !literal.hasPrefix("\\"),
                  switches.count == 1 || switches[1].hasPrefix("\\") else { return nil }
            return literal
        case "FILENAME":
            guard let name = environment.fileName else { return nil }
            return switches.contains(where: { $0.lowercased() == "\\p" }) ? name : (name as NSString).lastPathComponent
        default:
            return nil
        }
    }

    /// A number in a field's `\*` format.
    public static func number(_ value: Int, _ format: String?) -> String {
        switch format {
        case "roman": return ListCounter.format(value, as: "lowerRoman")
        case "ROMAN": return ListCounter.format(value, as: "upperRoman")
        case "alphabetic": return ListCounter.format(value, as: "lowerLetter")
        case "ALPHABETIC": return ListCounter.format(value, as: "upperLetter")
        default:
            switch format?.lowercased() {
            case "ordinal": return ListCounter.format(value, as: "ordinal")
            case "cardtext": return ListCounter.format(value, as: "cardinalText").lowercased()
            case "ordtext": return ListCounter.format(value, as: "ordinalText").lowercased()
            default: return String(value)
            }
        }
    }

    /// A result in a field's `\*` case format: `Upper`, `Lower`, `FirstCap` or `Caps`.
    static func text(_ result: String, _ format: String) -> String {
        switch format.lowercased() {
        case "upper": return result.uppercased()
        case "lower": return result.lowercased()
        case "firstcap": return result.prefix(1).uppercased() + result.dropFirst()
        case "caps":
            var capitalised = ""
            var startsWord = true
            for character in result {
                capitalised += startsWord ? character.uppercased() : String(character)
                startsWord = character.isWhitespace
            }
            return capitalised
        default: return result
        }
    }

    /// A date in Word's picture: `d`, `M`, `yy`, `H`, `h`, `mm`, `am/pm` and quoted text.
    public static func date(_ date: Date, picture: String, timeZone: TimeZone? = nil) -> String {
        dateFormatter(picture: picture, timeZone: timeZone).string(from: date)
    }

    static func dateFormatter(picture: String, timeZone: TimeZone? = nil) -> DateFormatter {
        var pattern = ""
        var quoted = false
        var index = picture.startIndex
        while index < picture.endIndex {
            let rest = picture[index...]
            if quoted || rest.first == "'" {
                if rest.first == "'" { quoted.toggle() }
                pattern.append(picture[index])
                index = picture.index(after: index)
                continue
            }
            if rest.hasPrefix("ddd") {
                let long = rest.hasPrefix("dddd")
                pattern += long ? "EEEE" : "EEE"
                index = picture.index(index, offsetBy: long ? 4 : 3)
                continue
            }
            if rest.prefix(5).lowercased() == "am/pm" {
                pattern += "a"
                index = picture.index(index, offsetBy: 5)
                continue
            }
            let character = picture[index]
            switch character {
            case "d", "M", "y", "H", "h", "m", "s":
                pattern.append(character)
            default:
                pattern += character.isLetter ? "'\(character)'" : String(character)
            }
            index = picture.index(after: index)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        if let timeZone { formatter.timeZone = timeZone }
        formatter.dateFormat = pattern
        return formatter
    }

    /// Each bookmark's text, across the paragraphs it spans.
    public static func bookmarkTexts(in blocks: [Block]) -> [String: String] {
        var open: [String: String] = [:]
        var texts: [String: String] = [:]
        for paragraph in blocks.flatMap(\.paragraphs) {
            for inline in paragraph.inlines {
                if let marker = BookmarkAnchors.marker(inline) {
                    if marker.isStart, let name = marker.name {
                        open[marker.id] = name
                        texts[name] = ""
                    } else {
                        open[marker.id] = nil
                    }
                    continue
                }
                guard part(of: inline) == nil else { continue }
                for name in open.values { texts[name, default: ""] += inline.plainText }
            }
            for name in open.values { texts[name, default: ""] += "\n" }
        }
        return texts.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: - Making fields

    /// A field's parts as inlines, with its result, in a format.
    public static func inlines(code: String, result: String, format: RunFormat) -> [Inline] {
        func child(_ xml: String) -> Inline { Inline(.runChild(xml: xml, display: nil), format: format) }
        return [
            child("<w:fldChar w:fldCharType=\"begin\"/>"),
            child("<w:instrText xml:space=\"preserve\"> \(XMLLite.escape(code)) </w:instrText>"),
            child("<w:fldChar w:fldCharType=\"separate\"/>"),
            Inline(.text(result.isEmpty ? " " : result), format: format),
            child("<w:fldChar w:fldCharType=\"end\"/>"),
        ]
    }
}

extension Fields.Part: Equatable {}
