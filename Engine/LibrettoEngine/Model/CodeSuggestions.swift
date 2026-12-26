import Foundation

/// Something a code editor offers to finish the word being typed with.
public struct CodeCompletion: Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// A piece of the language's syntax, such as an `if` with its braces.
        case snippet
        case keyword
        /// A word already in the file.
        case word
    }

    public var label: String
    public var kind: Kind
    /// What goes in: `$0` where the caret goes, a tab at a line's start for each level of indent.
    public var template: String

    public init(label: String, kind: Kind, template: String? = nil) {
        self.label = label
        self.kind = kind
        self.template = template ?? label
    }

    /// The first line of what goes in, with `…` where the caret goes, as a list of completions shows a snippet.
    public var preview: String {
        let line = template.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? template
        return line.replacingOccurrences(of: "$0", with: "…").trimmingCharacters(in: .whitespaces)
    }
}

/// The symbols and syntax a code editor offers for a language, and the words
/// it can finish from what the file already holds.
public enum CodeSuggestions {
    // MARK: - Symbols

    /// The symbols a bar above the keyboard offers, the most used first; none for plain text.
    public static func symbols(for language: SourceLanguage) -> [String] {
        switch language {
        case .plainText, .diff: return []
        case .markdown: return ["#", "*", "_", "`", "-", "[", "]", "(", ")", ">", "!", "|", "~", ":", "<", "\\"]
        case .swift: return ["{", "}", "(", ")", "[", "]", ".", ":", "=", "\"", "!", "?", "->", "_", "<", ">", "&", "|", "+", "-", "*", "/", "\\", "@", "#"]
        case .python: return ["(", ")", ":", "[", "]", ".", ",", "=", "\"", "'", "_", "#", "{", "}", "+", "-", "*", "/", "<", ">", "%", "@", "\\"]
        case .javaScript, .typeScript:
            return ["{", "}", "(", ")", ";", ".", "=", "=>", "\"", "'", "`", "[", "]", ":", ",", "!", "&", "|", "<", ">", "+", "-", "*", "/", "$", "?"]
        case .html, .xml: return ["<", ">", "/", "=", "\"", "'", "</", "!", "-", "&", ";", ":", "#", "{", "}"]
        case .css, .scss, .less: return ["{", "}", ":", ";", ".", "#", "-", "(", ")", ",", "%", "!", "\"", "'", "@", "$", "&", ">", "*"]
        case .shell, .dockerfile: return ["$", "|", "&", ";", ">", "<", "\"", "'", "-", "/", "~", "*", "{", "}", "[", "]", "(", ")", "=", "#", "\\", "`"]
        case .makefile: return ["$", "(", ")", ":", "=", "@", "%", "-", "/", "\\", "*", "#", "\"", "'", "|", "&", ";", ">"]
        case .json: return ["{", "}", "[", "]", "\"", ":", ",", ".", "-"]
        case .yaml: return [":", "-", "\"", "'", "#", "[", "]", "{", "}", "|", ">", "&", "*", ","]
        case .toml, .ini: return ["=", "[", "]", "\"", "'", ".", ",", "{", "}", "#", ";", "-", ":"]
        case .sql: return ["(", ")", "*", ",", ";", "=", "'", ".", "<", ">", "%", "_", "-", "\""]
        case .graphQL: return ["{", "}", "(", ")", ":", "$", "!", "[", "]", "@", "\"", "=", ",", "#", "..."]
        case .rust: return ["{", "}", "(", ")", ";", ":", "::", ".", "=", "&", "!", "<", ">", "->", "=>", "[", "]", "\"", "'", "|", "_", "*", "#", "?"]
        case .go: return ["{", "}", "(", ")", ":=", ".", "=", "\"", "[", "]", "*", "&", ",", ":", "!", "<", ">", "_", "+", "-", "/", "`", "|"]
        case .php: return ["$", ";", "(", ")", "{", "}", "->", "=>", "=", "\"", "'", "[", "]", ".", ",", ":", "!", "<", ">", "?", "&", "|", "/", "*"]
        case .ruby, .elixir:
            return [".", "(", ")", "|", ":", "=", "\"", "'", "#", "{", "}", "[", "]", "@", "!", "?", "<", ">", "_", "&", "-", "+", "*", "/"]
        case .objectiveC: return ["[", "]", "{", "}", "(", ")", ";", "@", "*", "\"", ".", ":", "=", "^", "!", "&", "|", "<", ">", "#", "-", "+", "/"]
        case .c, .cPlusPlus:
            return ["{", "}", "(", ")", ";", "*", "&", "->", ".", "=", "\"", "'", "[", "]", "<", ">", "#", ":", ",", "!", "|", "+", "-", "/", "%"]
        case .haskell: return ["(", ")", "=", "->", "<-", "::", ".", "$", "[", "]", ",", "|", "\\", "\"", "'", "_", "<", ">", "+", "-", "*", "/"]
        case .r: return ["<-", "(", ")", "$", "[", "]", "{", "}", "\"", "'", ",", "=", "%>%", "|>", "~", ":", "#", "!", "&", "|", "+", "-", "*", "/"]
        case .lua: return ["(", ")", "=", ".", ":", "\"", "'", ",", "{", "}", "[", "]", "#", "..", "~=", "<", ">", "+", "-", "*", "/"]
        case .perl: return ["$", "@", "%", ";", "(", ")", "{", "}", "->", "=>", "=", "\"", "'", "[", "]", "~", "/", "\\", ".", ",", "!", "<", ">"]
        case .cSharp, .java, .kotlin, .dart, .scala, .zig:
            return ["{", "}", "(", ")", ";", ".", "=", "\"", "'", "[", "]", "<", ">", ":", ",", "!", "?", "&", "|", "+", "-", "*", "/", "@", "_"]
        }
    }

    // MARK: - The word being typed

    /// The word just before `location` that completions would finish, if one is being typed there.
    public static func wordRange(before location: Int, in text: NSString, language: SourceLanguage) -> NSRange? {
        guard location > 0, location <= text.length else { return nil }
        var start = location
        while start > 0, isWordUnit(text.character(at: start - 1), language: language) { start -= 1 }
        guard start < location else { return nil }
        // A number is no word.
        if let scalar = Unicode.Scalar(text.character(at: start)), CharacterSet.decimalDigits.contains(scalar) { return nil }
        // Nor is the start of a word whose rest follows the caret.
        if location < text.length, isWordUnit(text.character(at: location), language: language) { return nil }
        return NSRange(location: start, length: location - start)
    }

    static func isWordUnit(_ unit: UInt16, language: SourceLanguage) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return true
        case 0x24: return language.wordsTakeDollar
        case 0x2D: return language.wordsTakeHyphens
        case 0x00...0x7F: return false
        default:
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.letters.contains(scalar)
        }
    }

    // MARK: - Completions

    /// What to offer for `prefix`: the language's syntax that starts with it,
    /// then its keywords, then the words in `words` most used first.
    public static func completions(
        for prefix: String, language: SourceLanguage, words: CodeWordIndex = CodeWordIndex(), limit: Int = 12
    ) -> [CodeCompletion] {
        guard !prefix.isEmpty, language != .plainText, language != .markdown else { return [] }
        let ignoresCase = language.keywordsIgnoreCase
        func matches(_ candidate: String, exactCase: Bool) -> Bool {
            let key = Self.key(candidate)
            guard key.count >= prefix.count else { return false }
            return exactCase && !ignoresCase
                ? key.hasPrefix(prefix)
                : key.lowercased().hasPrefix(prefix.lowercased())
        }
        var results: [CodeCompletion] = []
        var seen: Set<String> = []
        func add(_ completion: CodeCompletion) {
            guard results.count < limit, seen.insert(completion.label).inserted else { return }
            results.append(completion)
        }
        let snippets = Self.snippets(for: language)
        let keywords = language.keywords.sorted { ($0.count, $0) < ($1.count, $1) }
        for exactCase in [true, false] {
            for snippet in snippets where matches(snippet.label, exactCase: exactCase) { add(snippet) }
            for keyword in keywords where matches(keyword, exactCase: exactCase) && keyword != prefix {
                add(CodeCompletion(label: keyword, kind: .keyword))
            }
        }
        for word in words.words(startingWith: prefix) where word != prefix { add(CodeCompletion(label: word, kind: .word)) }
        return results
    }

    /// What a completion's label is matched by: the label without the symbols that lead it, as `include` for `#include`.
    static func key(_ label: String) -> String {
        String(label.drop { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" })
    }

    /// The edit that puts `completion` in place of the word `range` holds: its
    /// template's lines indented as the line it goes on is, each tab at a
    /// line's start a level of `indent`, and the caret where the template says.
    /// Symbols leading its label that the text already has before the word are not put in again.
    public static func edit(
        accepting completion: CodeCompletion, replacing range: NSRange, in text: NSString, language: SourceLanguage,
        indent: IndentUnit
    ) -> CodeEdit {
        var template = completion.template
        var range = range
        let lead = String(completion.label.prefix(completion.label.count - Self.key(completion.label).count))
        if !lead.isEmpty, template.hasPrefix(lead) {
            let before = text.substring(to: range.location)
            if before.hasSuffix(lead) {
                range = NSRange(location: range.location - (lead as NSString).length, length: range.length + (lead as NSString).length)
            }
        }
        let lineStart = text.lineRange(for: NSRange(location: range.location, length: 0)).location
        var index = lineStart
        while index < range.location, [0x20, 0x09].contains(text.character(at: index)) { index += 1 }
        let leading = text.substring(with: NSRange(location: lineStart, length: index - lineStart))
        let lines = template.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { number, line -> String in
            var line = Substring(line)
            var levels = 0
            while line.first == "\t" {
                levels += 1
                line = line.dropFirst()
            }
            let indented = String(repeating: language == .makefile ? "\t" : indent.text, count: levels) + line
            return number == 0 ? indented : leading + indented
        }
        template = lines.joined(separator: "\n")
        let caret = (template as NSString).range(of: "$0")
        let replacement = caret.location == NSNotFound ? template : (template as NSString).replacingCharacters(in: caret, with: "")
        let offset = caret.location == NSNotFound ? (replacement as NSString).length : caret.location
        return CodeEdit(range: range, replacement: replacement, selection: NSRange(location: range.location + offset, length: 0))
    }
}

extension SourceLanguage {
    /// Whether a `$` is part of a word, as in PHP's and the shell's variables.
    var wordsTakeDollar: Bool {
        switch self {
        case .php, .shell, .javaScript, .typeScript, .perl, .makefile, .dockerfile, .scss: return true
        default: return false
        }
    }

    /// Whether a word runs on through hyphens, as CSS's property names do.
    var wordsTakeHyphens: Bool {
        switch self {
        case .css, .scss, .less, .html, .xml: return true
        default: return false
        }
    }
}

/// The words in a file, with how often each is used, for completions to offer.
public struct CodeWordIndex: Equatable, Sendable {
    private var counts: [String: Int] = [:]
    private var sorted: [String] = []

    public init() {}

    public init(text: String, language: SourceLanguage, skipping range: NSRange? = nil) {
        let units = Array(text.utf16)
        var start: Int?
        func end(at index: Int) {
            defer { start = nil }
            guard let from = start, index - from >= 3, from < units.count else { return }
            if from == range?.location { return }
            if (0x30...0x39).contains(units[from]) { return }
            counts[String(decoding: units[from..<index], as: UTF16.self), default: 0] += 1
        }
        for (index, unit) in units.enumerated() {
            if CodeSuggestions.isWordUnit(unit, language: language) {
                if start == nil { start = index }
            } else if start != nil {
                end(at: index)
            }
        }
        end(at: units.count)
        sorted = counts.keys.sorted()
    }

    /// The words that start with `prefix`, in any case, the most used first.
    public func words(startingWith prefix: String) -> [String] {
        let lower = prefix.lowercased()
        return sorted.filter { $0.lowercased().hasPrefix(lower) }
            .sorted { (counts[$0] ?? 0, $1) > (counts[$1] ?? 0, $0) }
    }

    public var isEmpty: Bool { counts.isEmpty }
}
