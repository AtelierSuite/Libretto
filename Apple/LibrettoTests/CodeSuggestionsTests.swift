import Foundation
import Testing
@testable import LibrettoEngine

@Suite("Suggestions in the code editor")
struct CodeSuggestionsTests {
    /// Accepts the completion labelled `label` for the word before `|` in `marked`, and returns the text with `|` at the caret.
    private func accept(_ label: String, in marked: String, language: SourceLanguage, indent: IndentUnit = .spaces(4)) throws -> String {
        let location = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "") as NSString
        let range = try #require(CodeSuggestions.wordRange(before: location, in: text, language: language))
        let prefix = text.substring(with: range)
        let completion = try #require(CodeSuggestions.completions(for: prefix, language: language).first { $0.label == label })
        let edit = CodeSuggestions.edit(accepting: completion, replacing: range, in: text, language: language, indent: indent)
        let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
        return result.replacingCharacters(in: edit.selection, with: "|")
    }

    @Test("The language's syntax comes first, then its keywords, then the file's words most used first")
    func ordering() {
        let words = CodeWordIndex(text: "let gamma = 1\nlet gamut = gamma + gamma", language: .swift)
        let labels = CodeSuggestions.completions(for: "g", language: .swift, words: words).map(\.label)
        #expect(labels.prefix(2) == ["guard let", "guard"])
        #expect(labels.contains("get"))
        #expect(Array(labels.suffix(2)) == ["gamma", "gamut"])
        #expect(CodeSuggestions.completions(for: "", language: .swift).isEmpty)
        #expect(CodeSuggestions.completions(for: "de", language: .plainText).isEmpty)
    }

    @Test("A snippet is indented as its line is, and leaves the caret where its template says")
    func snippetIndent() throws {
        #expect(try accept("if", in: "    i|", language: .swift) == "    if | {\n        \n    }")
        #expect(try accept("def", in: "\tde|", language: .python, indent: .tab) == "\tdef |():\n\t\t")
        #expect(try accept("print", in: "pr|", language: .swift) == "print(|)")
    }

    @Test("A Makefile snippet's recipe starts with a tab, however the file is indented")
    func makefileIndent() throws {
        for completion in CodeSuggestions.completions(for: "", language: .makefile) + ["i", "t", "."].flatMap({ CodeSuggestions.completions(for: $0, language: .makefile) }) {
            let edit = CodeSuggestions.edit(accepting: completion, replacing: NSRange(location: 0, length: 0), in: "", language: .makefile, indent: .spaces(4))
            #expect(!edit.replacement.contains("\n    "), "\(completion.label)")
        }
    }

    @Test("A symbol leading a snippet's label is not typed twice")
    func leadingSymbol() throws {
        #expect(try accept("<div", in: "<di|", language: .html) == "<div>|</div>")
        #expect(try accept("<div", in: "di|", language: .html) == "<div>|</div>")
        #expect(try accept("#include", in: "#inc|", language: .c) == "#include <|>")
        #expect(try accept("@media", in: "@med|", language: .css) == "@media (max-width: |) {\n    \n}")
    }

    @Test("Keywords match in any case where the language's do, and words run on as the language's do")
    func words() throws {
        #expect(CodeSuggestions.completions(for: "sel", language: .sql).first?.label == "SELECT")
        let text = "a { font-si" as NSString
        let range = try #require(CodeSuggestions.wordRange(before: text.length, in: text, language: .css))
        #expect(text.substring(with: range) == "font-si")
        #expect(try accept("font-size", in: "a { font-si|", language: .css) == "a { font-size: |;")
        #expect(CodeSuggestions.wordRange(before: 3, in: "abc", language: .swift) == NSRange(location: 0, length: 3))
        #expect(CodeSuggestions.wordRange(before: 2, in: "abc", language: .swift) == nil)
        #expect(CodeSuggestions.wordRange(before: 2, in: "12", language: .swift) == nil)
        #expect(CodeSuggestions.wordRange(before: 3, in: "$na", language: .php) == NSRange(location: 0, length: 3))
    }

    @Test("Every language with code has symbols to offer, and plain text none")
    func symbols() {
        for language in SourceLanguage.allCases where language != .plainText && language != .diff {
            #expect(!CodeSuggestions.symbols(for: language).isEmpty)
        }
        #expect(CodeSuggestions.symbols(for: .plainText).isEmpty)
    }
}
