import Foundation
import Testing
@testable import Libretto
@testable import LibrettoEngine

@Suite("Markdown")
struct MarkdownTests {
    private func paragraphs(_ document: WordDocument) -> [Paragraph] {
        document.body.compactMap { block in
            guard case .paragraph(let paragraph) = block else { return nil }
            return paragraph
        }
    }

    private func roundTrip(_ text: String) -> String {
        MarkdownWriter.string(from: MarkdownReader.document(from: text))
    }

    // MARK: - Line structure

    @Test("Indentation counts spaces and expands tabs to stops of four")
    func indentation() {
        #expect(Markdown.indentation(of: "") == 0)
        #expect(Markdown.indentation(of: "abc") == 0)
        #expect(Markdown.indentation(of: "   a") == 3)
        #expect(Markdown.indentation(of: "\ta") == 4)
        #expect(Markdown.indentation(of: " \ta") == 4)
        #expect(Markdown.indentation(of: "   \ta") == 4)
        #expect(Markdown.indentation(of: "    \ta") == 8)
        #expect(Markdown.indentation(of: "\t\ta") == 8)
    }

    @Test("Line starts recognise headings, quotes, lists and fences, and reject non-starters")
    func lineStarts() {
        // Headings
        #expect(Markdown.lineStart("# One") == .heading(level: 1, text: "One"))
        #expect(Markdown.lineStart("###### Six") == .heading(level: 6, text: "Six"))
        #expect(Markdown.lineStart("####### Seven") == nil)
        #expect(Markdown.lineStart("#NoSpace") == nil)
        #expect(Markdown.lineStart("#") == .heading(level: 1, text: ""))
        #expect(Markdown.lineStart("## Title ##  ") == .heading(level: 2, text: "Title"))
        #expect(Markdown.lineStart("## Title#") == .heading(level: 2, text: "Title#"))
        #expect(Markdown.lineStart("   # Indented") == .heading(level: 1, text: "Indented"))
        #expect(Markdown.lineStart("    # Too far") == nil)

        // Quotes
        #expect(Markdown.lineStart("> quoted") == .quote(text: "quoted"))
        #expect(Markdown.lineStart(">tight") == .quote(text: "tight"))
        #expect(Markdown.lineStart(">") == .quote(text: ""))

        // Lists
        #expect(Markdown.lineStart("- a") == .item(.bulleted, indent: 0, contentOffset: 2, text: "a"))
        #expect(Markdown.lineStart("  + b") == .item(.bulleted, indent: 2, contentOffset: 4, text: "b"))
        #expect(Markdown.lineStart("* c") == .item(.bulleted, indent: 0, contentOffset: 2, text: "c"))
        #expect(Markdown.lineStart("12. num") == .item(.numbered, indent: 0, contentOffset: 4, text: "num"))
        #expect(Markdown.lineStart("3) paren") == .item(.numbered, indent: 0, contentOffset: 3, text: "paren"))
        #expect(Markdown.lineStart("1234567890. too long") == nil)
        #expect(Markdown.lineStart("1.nospace") == nil)
        #expect(Markdown.lineStart("-nospace") == nil)

        // Thematic breaks are not list items
        #expect(Markdown.lineStart("---") == nil)
        #expect(Markdown.lineStart("* * *") == nil)
        #expect(Markdown.lineStart("___") == nil)
        #expect(Markdown.lineStart("- - -") == nil)

        // Fences
        #expect(Markdown.lineStart("```swift") == .fence("`", length: 3))
        #expect(Markdown.lineStart("````") == .fence("`", length: 4))
        #expect(Markdown.lineStart("```a`b") == nil)
        #expect(Markdown.lineStart("~~~a`b") == .fence("~", length: 3))
        #expect(Markdown.lineStart("``") == nil)
        #expect(Markdown.closesFence("```", character: "`", length: 3))
        #expect(Markdown.closesFence("````  ", character: "`", length: 3))
        #expect(!Markdown.closesFence("``", character: "`", length: 3))
        #expect(!Markdown.closesFence("``` text", character: "`", length: 3))
        #expect(!Markdown.closesFence("~~~", character: "`", length: 3))
    }

    // MARK: - Block and inline reader

    @Test("Headings, quotes and lists take Libretto's styles")
    func blocks() {
        let document = MarkdownReader.document(from: """
            # Title

            Some text
            on two lines.

            > Quoted

            - One
              - Nested
            1. First
            """)
        let paragraphs = paragraphs(document)
        #expect(paragraphs.map(\.plainText) == ["Title", "Some text\non two lines.", "Quoted", "One", "Nested", "First"])
        #expect(paragraphs[0].properties.styleID == "Heading1")
        #expect(paragraphs[2].properties.styleID == "Quote")
        #expect(document.styles.styles["Quote"]?.paragraphProperties.alignment == nil)
        #expect(document.styles.styles["Quote"]?.paragraphProperties.indentLeft == 360)
        #expect(paragraphs[3].properties.list?.level == 0)
        #expect(paragraphs[4].properties.list?.level == 1)
        #expect(paragraphs[4].properties.list?.numberingID == paragraphs[3].properties.list?.numberingID)
        #expect(paragraphs[5].properties.list.flatMap { document.numbering.kind(of: $0.numberingID) } == .numbered)
    }

    @Test("Reader handles heading levels, fenced and indented code, quotes, nested lists and empty input")
    func readerBlockEdgeCases() {
        // Empty and whitespace-only input produces an empty default document.
        let empty = MarkdownReader.document(from: "   \n\t\n")
        #expect(paragraphs(empty).map(\.plainText) == [""])

        // H1-H6 map to Heading1-Heading3 (H4-H6 clamp to Heading3).
        let headings = paragraphs(MarkdownReader.document(from: "# H1\n## H2\n### H3\n#### H4\n###### H6"))
        #expect(headings.map(\.properties.styleID) == ["Heading1", "Heading2", "Heading3", "Heading3", "Heading3"])
        #expect(headings.map(\.plainText) == ["H1", "H2", "H3", "H4", "H6"])

        // Longer fence is not closed by a shorter fence or a different character; unclosed fence runs to EOF.
        let fenced = paragraphs(MarkdownReader.document(from: """
            ````
            ```
            ~~~
            ````

            ~~~
            unclosed
            """))
        #expect(fenced.map(\.plainText) == ["````", "```", "~~~", "````", "~~~", "unclosed"])
        #expect(fenced.allSatisfy { $0.properties.spacingAfter == 0 })

        // Indented code preserves internal blank lines and drops trailing blank lines; indented line after paragraph continues it.
        let indented = paragraphs(MarkdownReader.document(from: "Para\n    not code\n\n    line 1\n\n    line 2\n\n"))
        #expect(indented.map(\.plainText) == ["Para\nnot code", "    line 1", "", "    line 2"])
        #expect(indented[0].properties.spacingAfter != 0)
        #expect(indented[1].properties.spacingAfter == 0)
        #expect(indented[3].properties.spacingAfter == 0)

        // List item continuation across a blank line when indented, and ending when unindented.
        let listContinuation = paragraphs(MarkdownReader.document(from: "- item\n  same\n\n  still item\n\noutside"))
        #expect(listContinuation.map(\.plainText) == ["item\nsame\nstill item", "outside"])
        #expect(listContinuation[0].properties.list != nil)
        #expect(listContinuation[1].properties.list == nil)
    }

    @Test("Emphasis, code and links become formatting")
    func inlines() throws {
        let spans = MarkdownInlineReader.spans("Plain **bold** *it* ~~gone~~ `x*y` [site](https://example.com/) 2*3")
        #expect(spans.map(\.text) == ["Plain ", "bold", " ", "it", " ", "gone", " ", "x*y", " ", "site", " 2*3"])
        #expect(spans[1].marks.bold)
        #expect(spans[3].marks.italic)
        #expect(spans[5].marks.struckThrough)
        #expect(spans[7].marks.code)
        #expect(spans[9].marks.link == URL(string: "https://example.com/"))
        #expect(MarkdownInlineReader.spans("snake_case_name").count == 1)
        #expect(MarkdownInlineReader.spans("***both***").first?.marks == MarkdownMarks(bold: true, italic: true))
    }

    @Test("Inline reader obeys CommonMark emphasis flanking, code spans, escapes and link rules")
    func inlineEdgeCases() {
        // Intraword * works, intraword _ does not; spaces prevent flanking; punctuation allows flanking.
        let intra = MarkdownInlineReader.spans("a*b*c a_b_c (*p*) (_q_) a * b * c")
        #expect(intra.first { $0.text == "b" }?.marks.italic == true)
        #expect(intra.contains { $0.text.contains("a_b_c") && !$0.marks.italic })
        #expect(intra.first { $0.text == "p" }?.marks.italic == true)
        #expect(intra.first { $0.text == "q" }?.marks.italic == true)
        #expect(intra.contains { $0.text.contains("* b *") && !$0.marks.italic })

        // Nested emphasis and unmatched delimiters.
        let nested = MarkdownInlineReader.spans("**bold *and italic* end** *unclosed")
        #expect(nested.map(\.text) == ["bold ", "and italic", " end", " *unclosed"])
        #expect(nested[0].marks == MarkdownMarks(bold: true))
        #expect(nested[1].marks == MarkdownMarks(bold: true, italic: true))
        #expect(nested[2].marks == MarkdownMarks(bold: true))
        #expect(nested[3].marks == MarkdownMarks())

        // Single and triple tildes stay literal; only double tildes strike through.
        #expect(MarkdownInlineReader.spans("~a~ ~~~b~~~") == [MarkdownSpan(text: "~a~ ~~~b~~~", marks: MarkdownMarks())])

        // Multi-backtick code spans, space stripping, and unmatched backticks.
        let code = MarkdownInlineReader.spans("``a ` b`` ` x ` `  ` ``unclosed")
        #expect(code.map(\.text) == ["a ` b", " ", "x", " ", "  ", " ``unclosed"])
        #expect(code[0].marks.code && code[2].marks.code && code[4].marks.code)
        #expect(!code[5].marks.code)

        // Backslash escapes only ASCII punctuation.
        #expect(MarkdownInlineReader.spans("\\*a\\* \\a \\\\") == [MarkdownSpan(text: "*a* \\a \\", marks: MarkdownMarks())])

        // Formatted link text, balanced parens in URL, and literal fallback for titled/empty links and images.
        let link = MarkdownInlineReader.spans("[**Swift**](https://en.wikipedia.org/wiki/Swift_(lang))")
        #expect(link == [MarkdownSpan(text: "Swift", marks: MarkdownMarks(bold: true, link: URL(string: "https://en.wikipedia.org/wiki/Swift_(lang)")))])
        #expect(MarkdownInlineReader.spans("[titled](https://a.b \"T\") [empty]() ![img](a.png)") == [
            MarkdownSpan(text: "[titled](https://a.b \"T\") [empty]() ![img](a.png)", marks: MarkdownMarks()),
        ])
    }

    @Test("Markdown Libretto does not model saves back as it was written")
    func faithful() {
        let text = """
            # Libretto

            A *word* processor for `.docx`, with **bold** and [links](https://example.com/a_b).
            Pictures ![logo](img/logo_v2.png) and <b>HTML</b> stay, as do 2 * 3 and snake_case.

            | Column | Other |
            | --- | --- |
            | a | b |

            ```swift
            let x = a * b_c
            ```

            ---

            - Item one
            - Item **two**
              - Nested

            1. First
            2. Second

            > A quote
            > on two lines
            >
            > and another paragraph.

                indented code
            """
        #expect(roundTrip(text) == text + "\n")
    }

    @Test("Text that looks like Markdown is escaped when written")
    func escaping() {
        var document = WordDocument()
        var bold = Inline(.text("bold"))
        bold.format.style.isBold = true
        document.body = [
            .paragraph(Paragraph(text: "# not a heading")),
            .paragraph(Paragraph(text: "1. not a list")),
            .paragraph(Paragraph(text: "*stars* and [brackets](x)")),
            .paragraph(Paragraph(inlines: [Inline(.text("a ")), bold, Inline(.text(" word"))])),
        ]
        let text = MarkdownWriter.string(from: document)
        #expect(text == "\\# not a heading\n\n1\\. not a list\n\n\\*stars\\* and \\[brackets\\](x)\n\na **bold** word\n")
        let reread = paragraphs(MarkdownReader.document(from: text))
        #expect(reread.map(\.plainText) == ["# not a heading", "1. not a list", "*stars* and [brackets](x)", "a bold word"])
        #expect(reread.allSatisfy { $0.properties.styleID == nil && $0.properties.list == nil })
    }

    @Test("Formatting given in Libretto is written as Markdown")
    func writingFormatting() {
        var document = WordDocument()
        var heading = Paragraph(text: "Heading")
        heading.properties.styleID = "Heading2"
        var item = Paragraph(text: "Item")
        item.properties.list = ListReference(numberingID: document.numbering.addList(.numbered), level: 0)
        var link = Inline(.text("here"))
        link.hyperlink = Hyperlink(url: URL(string: "https://example.com/"), attributesXML: "")
        var code = Inline(.text("code"))
        code.format.style.fontName = Markdown.codeFont
        var spaced = Inline(.text(" italic "))
        spaced.format.style.isItalic = true
        document.body = [
            .paragraph(heading),
            .paragraph(item),
            .paragraph(item),
            .paragraph(Paragraph(inlines: [Inline(.text("See")), spaced, link, Inline(.text(" and ")), code])),
        ]
        #expect(MarkdownWriter.string(from: document) == """
            ## Heading

            1. Item
            2. Item

            See *italic* [here](https://example.com/) and `code`

            """)
    }

    @Test("Writer escapes code spans with backticks, block starters and empty documents")
    func writerEdgeCases() {
        // Empty document writes empty string.
        #expect(MarkdownWriter.string(from: WordDocument()) == "")

        // Code spans containing backticks or spaces get padded longer fences and round-trip cleanly.
        var document = WordDocument()
        var backtickCode = Inline(.text("`a`"))
        backtickCode.format.style.fontName = Markdown.codeFont
        var paddedCode = Inline(.text(" x "))
        paddedCode.format.style.fontName = Markdown.codeFont
        var doubleBacktickCode = Inline(.text("a `` b"))
        doubleBacktickCode.format.style.fontName = Markdown.codeFont
        document.body = [
            .paragraph(Paragraph(inlines: [backtickCode, Inline(.text(" ")), paddedCode, Inline(.text(" ")), doubleBacktickCode])),
            .paragraph(Paragraph(text: "> not a quote")),
            .paragraph(Paragraph(text: "- not a list")),
            .paragraph(Paragraph(text: "```not a fence")),
        ]
        let written = MarkdownWriter.string(from: document)
        #expect(written == "`` `a` `` `  x  ` ```a `` b```\n\n\\> not a quote\n\n\\- not a list\n\n\\```not a fence\n")
        let reread = paragraphs(MarkdownReader.document(from: written))
        #expect(reread.map(\.plainText) == ["`a`  x  a `` b", "> not a quote", "- not a list", "```not a fence"])
        #expect(reread.allSatisfy { $0.properties.styleID == nil && $0.properties.list == nil })
    }

    // MARK: - Source, preview and rich text

    @Test("A Markdown file opens as its source and saves back exactly")
    func opensAsSource() throws {
        let file = Data("# Title\r\n\r\nSome *text*  \r\n".utf8)
        let document = try DocumentFile.read(file, format: .markdown)
        #expect(document.sourceLanguage == .markdown)
        #expect(PlainText.text(of: document) == "# Title\n\nSome *text*  ")
        #expect(try DocumentFile.data(for: document, format: .markdown) == file)
        let wrapper = FileWrapper(regularFileWithContents: file)
        wrapper.preferredFilename = "README.md"
        #expect(try DocumentFile.read(wrapper, contentType: .markdownDocument).sourceLanguage == .markdown)
    }

    @Test("Markdown source keeps its formatting saved as a Word document")
    func sourceAsWord() throws {
        let source = MarkdownEditing.source(text: "# Title", like: WordDocument())
        let rich = try DOCXReader.document(from: DocumentFile.data(for: source, format: .word))
        #expect(paragraphs(rich).first?.properties.styleID == "Heading1")
    }

    @Test("Rich text left as it was goes back to the source it came from")
    func richTextRoundTrip() {
        let original = "Some  *text*\n\n* one\n* two"
        var template = WordDocument()
        template.lineEnding = .crlf
        let source = MarkdownEditing.source(text: original, like: template)
        let (rich, kept) = MarkdownEditing.richText(from: source)
        #expect(source.sourceLanguage == .markdown && rich.sourceLanguage == nil)
        #expect(rich.lineEnding == .crlf)
        #expect(MarkdownEditing.isUnchanged(rich, kept: kept))
        #expect(PlainText.text(of: MarkdownEditing.source(from: rich, kept: kept)) == original)
        #expect(source.readingMarkdown.sourceLanguage == nil)
        #expect(paragraphs(template.readingMarkdown).count == paragraphs(template).count)

        var edited = rich
        edited.body.append(.paragraph(Paragraph(text: "More")))
        #expect(!MarkdownEditing.isUnchanged(edited, kept: kept))
        let written = MarkdownEditing.source(from: edited, kept: kept)
        #expect(written.sourceLanguage == .markdown)
        #expect(written.lineEnding == .crlf)
        #expect(PlainText.text(of: written).hasSuffix("\n\nMore"))
    }

    @Test("Tables read as tables, and are written back with their cells' formatting")
    func tables() {
        let document = MarkdownReader.document(from: "Intro\n\n| A | **B** |\n|:--|--:|\n| 1 | a \\| b |\n| 2 |")
        guard document.body.count == 2, case .table(let table) = document.body[1] else {
            Issue.record("No table")
            return
        }
        #expect(table.rows.count == 3 && table.rows[0].isHeader)
        #expect(table.rows.map { $0.cells.map(\.plainText) } == [["A", "B"], ["1", "a | b"], ["2", ""]])
        #expect(MarkdownReader.document(from: "- item\n\n| A |\n| - |").body.contains { if case .table = $0 { true } else { false } })
        #expect(MarkdownWriter.string(from: document) == "Intro\n\n| A | **B** |\n| --- | --- |\n| 1 | a \\| b |\n| 2 |  |\n")

        // Tables without outer pipes, pipes inside inline code, truncated long rows, and mismatched column counts.
        let compact = MarkdownReader.document(from: "A | B\n---|---\n`x | y` | z | extra")
        guard compact.body.count == 1, case .table(let compactTable) = compact.body[0] else {
            Issue.record("Expected compact table")
            return
        }
        #expect(compactTable.rows.map { $0.cells.map(\.plainText) } == [["A", "B"], ["x | y", "z"]])

        let mismatched = MarkdownReader.document(from: "| A | B |\n| --- |\n| 1 | 2 |")
        #expect(mismatched.body.allSatisfy { if case .paragraph = $0 { true } else { false } })
    }

    @Test("The preview draws blocks as HTML")
    func previewBlocks() {
        let html = MarkdownHTML.body(from: """
            # Title
            Sub
            ---

            > Quoted
            lazily

            ```swift
            let a = 1 < 2
            ```

                indented

            ***

            | A | B |
            |:--|--:|
            | 1 | 2 \\| 3 |
            """)
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<h2>Sub</h2>"))
        #expect(html.contains("<blockquote>\n<p>Quoted\nlazily</p>\n</blockquote>"))
        #expect(html.contains("<pre><code class=\"language-swift\">let a = 1 &lt; 2\n</code></pre>"))
        #expect(html.contains("<pre><code>indented</code></pre>"))
        #expect(html.contains("<hr>"))
        #expect(html.contains("<th style=\"text-align: left\">A</th><th style=\"text-align: right\">B</th>"))
        #expect(html.contains("<td style=\"text-align: left\">1</td><td style=\"text-align: right\">2 | 3</td>"))
    }

    @Test("The preview handles headings, nested quotes, fences, HTML blocks, tables and line endings")
    func previewBlockEdgeCases() {
        // CRLF and CR line endings normalize identically.
        #expect(MarkdownHTML.body(from: "# H1\r\n\r\nPara\r\n") == "<h1>H1</h1>\n<p>Para</p>\n")
        #expect(MarkdownHTML.body(from: "# H1\r\rPara") == "<h1>H1</h1>\n<p>Para</p>\n")

        // ATX levels 1-6, closing hashes, 7 hashes stays paragraph; setext === and ---.
        #expect(MarkdownHTML.body(from: "###### Six ###\n####### Seven") == "<h6>Six</h6>\n<p>####### Seven</p>\n")
        #expect(MarkdownHTML.body(from: "Line 1\nLine 2\n===") == "<h1>Line 1\nLine 2</h1>\n")
        #expect(MarkdownHTML.body(from: "Para\n\n---") == "<p>Para</p>\n<hr>\n")

        // Nested blockquotes and block elements inside quotes.
        #expect(MarkdownHTML.body(from: "> # Head\n>\n> > Deep") == "<blockquote>\n<h1>Head</h1>\n<blockquote>\n<p>Deep</p>\n</blockquote>\n</blockquote>\n")

        // Fenced code: tilde fences, nested fences, indented fences stripping matching indent, unclosed fence, info string escaping.
        #expect(MarkdownHTML.body(from: "~~~c++ extra\n```\n~~~") == "<pre><code class=\"language-c++\">```\n</code></pre>\n")
        #expect(MarkdownHTML.body(from: "  ```\n    two\n  ```") == "<pre><code>  two\n</code></pre>\n")
        #expect(MarkdownHTML.body(from: "````\n```\n````") == "<pre><code>```\n</code></pre>\n")
        #expect(MarkdownHTML.body(from: "```\nunclosed") == "<pre><code>unclosed\n</code></pre>\n")
        #expect(MarkdownHTML.body(from: "```a\"b\nx\n```") == "<pre><code class=\"language-a&quot;b\">x\n</code></pre>\n")

        // Indented code preserves internal blank lines and trims trailing blank lines.
        #expect(MarkdownHTML.body(from: "    a\n\n    b\n    \n") == "<pre><code>a\n\nb</code></pre>\n")

        // HTML blocks pass through verbatim until a blank line.
        #expect(MarkdownHTML.body(from: "<div>\nhello\n</div>\n\nafter") == "<div>\nhello\n</div>\n<p>after</p>\n")
        #expect(MarkdownHTML.body(from: "<!-- note -->\n\npara") == "<!-- note -->\n<p>para</p>\n")

        // Tables: center alignment, optional outer pipes, pipes in code, short/long rows, header-only, mismatched columns.
        let table = MarkdownHTML.body(from: "A | B | C\n---|:---:|---:\n`x|y` | 2\n1 | 2 | 3 | 4")
        #expect(table.contains("<th>A</th><th style=\"text-align: center\">B</th><th style=\"text-align: right\">C</th>"))
        #expect(table.contains("<td><code>x|y</code></td><td style=\"text-align: center\">2</td><td style=\"text-align: right\"></td>"))
        #expect(table.contains("<td>1</td><td style=\"text-align: center\">2</td><td style=\"text-align: right\">3</td>"))

        let headerOnly = MarkdownHTML.body(from: "| Only |\n| --- |")
        #expect(headerOnly.contains("<thead>") && !headerOnly.contains("<tbody>"))

        let notTable = MarkdownHTML.body(from: "| A | B |\n| --- |")
        #expect(!notTable.contains("<table>"))
    }

    @Test("The preview draws lists, tight and loose, nested and with tasks")
    func previewLists() {
        #expect(MarkdownHTML.body(from: "- a\n- b\n  - c") == "<ul>\n<li>a</li>\n<li>b\n<ul>\n<li>c</li>\n</ul></li>\n</ul>\n")
        #expect(MarkdownHTML.body(from: "1. a\n\n2. b") == "<ol>\n<li><p>a</p></li>\n<li><p>b</p></li>\n</ol>\n")
        #expect(MarkdownHTML.body(from: "3) c") == "<ol start=\"3\">\n<li>c</li>\n</ol>\n")
        let tasks = MarkdownHTML.body(from: "- [ ] todo\n- [x] done")
        #expect(tasks.contains("<li class=\"task\"><input type=\"checkbox\" disabled> todo</li>"))
        #expect(tasks.contains("<input type=\"checkbox\" disabled checked> done"))
    }

    @Test("The preview handles list edge cases: markers, tasks, start zero, paragraph interruption and fenced code in items")
    func previewListEdgeCases() {
        // Different bullet markers create separate lists.
        #expect(MarkdownHTML.body(from: "- a\n* b") == "<ul>\n<li>a</li>\n</ul>\n<ul>\n<li>b</li>\n</ul>\n")

        // Ordered list starting at 0 uses start="0".
        #expect(MarkdownHTML.body(from: "0. zero") == "<ol start=\"0\">\n<li>zero</li>\n</ol>\n")

        // Uppercase [X] is checked; invalid task markers stay plain list items.
        #expect(MarkdownHTML.body(from: "- [X] done\n- [a] nope\n- [x]nospace")
            == "<ul>\n<li class=\"task\"><input type=\"checkbox\" disabled checked> done</li>\n<li>[a] nope</li>\n<li>[x]nospace</li>\n</ul>\n")

        // Paragraph interruption: 1. interrupts, 2. does not, empty bullet (*) does not.
        #expect(MarkdownHTML.body(from: "Para\n1. item") == "<p>Para</p>\n<ol>\n<li>item</li>\n</ol>\n")
        #expect(MarkdownHTML.body(from: "Para\n2. not list") == "<p>Para\n2. not list</p>\n")
        #expect(MarkdownHTML.body(from: "Para\n*") == "<p>Para\n*</p>\n")

        // A blank line inside a fenced code block in a list item does not make the list loose.
        let fencedInList = MarkdownHTML.body(from: "- a\n  ```\n  x\n\n  y\n  ```\n- b")
        #expect(fencedInList.contains("<pre><code>x\n\ny\n</code></pre>"))
        #expect(!fencedInList.contains("<p>"))
    }

    @Test("The preview draws inlines: emphasis, code, links, pictures and breaks")
    func previewInlines() {
        func inline(_ text: String) -> String {
            var html = MarkdownHTML.body(from: text)
            html = String(html.dropFirst(3).dropLast(5))
            return html
        }
        #expect(inline("*a* **b** ***c*** ~~d~~ _e_ snake_case") == "<em>a</em> <strong>b</strong> <em><strong>c</strong></em> <del>d</del> <em>e</em> snake_case")
        #expect(inline("`a <b>` \\*x\\*") == "<code>a &lt;b&gt;</code> *x*")
        #expect(inline("[t](http://x.com \"T\") ![p](i.png)") == "<a href=\"http://x.com\" title=\"T\">t</a> <img src=\"i.png\" alt=\"p\">")
        #expect(inline("<https://a.b> see https://c.d/e.") == "<a href=\"https://a.b\">https://a.b</a> see <a href=\"https://c.d/e\">https://c.d/e</a>.")
        #expect(inline("a  \nb\\\nc\nd") == "a<br>\nb<br>\nc\nd")
        #expect(inline("x <kbd>K</kbd> &amp; & y") == "x <kbd>K</kbd> &amp; &amp; y")
        #expect(MarkdownHTML.body(from: "[ref][1]\n\n[1]: http://r.example \"R\"") == "<p><a href=\"http://r.example\" title=\"R\">ref</a></p>\n")
    }

    @Test("The preview handles inline edge cases: links, references, bare links, autolinks, code and HTML")
    func previewInlineEdgeCases() {
        func inline(_ text: String) -> String {
            let html = MarkdownHTML.body(from: text)
            return String(html.dropFirst(3).dropLast(5))
        }

        // Emphasis: intraword *, single ~ strikethrough, triple ~~~ literal, multi-backtick code with newline.
        #expect(inline("a*b*c ~del~ ~~~raw~~~ ``a ` b``") == "a<em>b</em>c <del>del</del> ~~~raw~~~ <code>a ` b</code>")
        #expect(inline("`a\nb`") == "<code>a b</code>")

        // Inline links: angle-bracket URL with spaces, balanced parens, single/paren titles, formatted link text, formatted image alt.
        #expect(inline("[s](<https://a.b/c d> 'Single')") == "<a href=\"https://a.b/c%20d\" title=\"Single\">s</a>")
        #expect(inline("[w](https://en.wikipedia.org/wiki/Swift_(lang) (Paren))")
            == "<a href=\"https://en.wikipedia.org/wiki/Swift_(lang)\" title=\"Paren\">w</a>")
        #expect(inline("[**bold**](https://a.b) ![*alt*](x.png \"Pic\")")
            == "<a href=\"https://a.b\"><strong>bold</strong></a> <img src=\"x.png\" alt=\"alt\" title=\"Pic\">")

        // Reference links: full, collapsed, shortcut, case/space normalization, first definition wins, image ref, undefined.
        let refs = MarkdownHTML.body(from: """
            [Full][My  Ref] [My Ref][] [MY REF] ![Pic][my ref] [Missing][none]

            [my ref]: <https://first.example/a b> 'First'
            [MY REF]: https://second.example
            """)
        #expect(refs.contains("<a href=\"https://first.example/a%20b\" title=\"First\">Full</a>"))
        #expect(refs.contains("<a href=\"https://first.example/a%20b\" title=\"First\">My Ref</a>"))
        #expect(refs.contains("<a href=\"https://first.example/a%20b\" title=\"First\">MY REF</a>"))
        #expect(refs.contains("<img src=\"https://first.example/a%20b\" alt=\"Pic\" title=\"First\">"))
        #expect(refs.contains("[Missing][none]"))

        // Autolinks (email) and bare links (www., balanced parens, unmatched ), inside word).
        #expect(inline("<hi@example.com>") == "<a href=\"mailto:hi@example.com\">hi@example.com</a>")
        #expect(inline("www.example.com/a_(b)!") == "<a href=\"http://www.example.com/a_(b)\">www.example.com/a_(b)</a>!")
        #expect(inline("(https://example.com/x)") == "(<a href=\"https://example.com/x\">https://example.com/x</a>)")
        #expect(inline("foohttps://example.com") == "foohttps://example.com")

        // HTML entities (named, numeric, hex) and inline HTML comments.
        #expect(inline("&#65; &#x42; &nbsp; &not; & a<!-- c -->b") == "&#65; &#x42; &nbsp; &not; &amp; a<!-- c -->b")
    }

    @Test("The preview shows front matter as it is, apart")
    func previewFrontMatter() {
        #expect(MarkdownHTML.body(from: "---\ntitle: x\n---\n# H") == "<pre class=\"front-matter\"><code>title: x</code></pre>\n<h1>H</h1>\n")
        #expect(MarkdownHTML.body(from: "---\nkey: <val>\n...\nBody") == "<pre class=\"front-matter\"><code>key: &lt;val&gt;</code></pre>\n<p>Body</p>\n")
        #expect(MarkdownHTML.body(from: "---\n# Just a rule") == "<hr>\n<h1>Just a rule</h1>\n")
        let page = MarkdownHTML.page(from: "# Hi", title: "A & <B>")
        #expect(page.contains("<title>A &amp; &lt;B&gt;</title>"))
        #expect(page.contains("<article class=\"markdown\">\n<h1>Hi</h1>\n\n</article>"))
    }

    // MARK: - Nested and adjacent formatting

    @Test("The preview nests emphasis, strikethrough, code and links inside one another", arguments: [
        ("***a** b*", "<em><strong>a</strong> b</em>"),
        ("***a* b**", "<strong><em>a</em> b</strong>"),
        ("*a **b** c*", "<em>a <strong>b</strong> c</em>"),
        ("_a **b** c_", "<em>a <strong>b</strong> c</em>"),
        ("__a *b* c__", "<strong>a <em>b</em> c</strong>"),
        ("*a _b_ c*", "<em>a <em>b</em> c</em>"),
        ("a***b***c", "a<em><strong>b</strong></em>c"),
        ("~~a **b** c~~", "<del>a <strong>b</strong> c</del>"),
        ("**~~a~~**", "<strong><del>a</del></strong>"),
        ("*~~**a**~~*", "<em><del><strong>a</strong></del></em>"),
        ("*`a`*", "<em><code>a</code></em>"),
        ("`**a**`", "<code>**a**</code>"),
        ("*a `*` b*", "<em>a <code>*</code> b</em>"),
        ("**a \\*\\* b**", "<strong>a ** b</strong>"),
        ("**[a](u)**", "<strong><a href=\"u\">a</a></strong>"),
        ("[*a* **b** `c` ~~d~~](u)", "<a href=\"u\"><em>a</em> <strong>b</strong> <code>c</code> <del>d</del></a>"),
        ("*[a](u)* b", "<em><a href=\"u\">a</a></em> b"),
        ("[***a***](u)", "<a href=\"u\"><em><strong>a</strong></em></a>"),
        ("**![a](p.png)**", "<strong><img src=\"p.png\" alt=\"a\"></strong>"),
        ("![**a** *b* `c`](p.png)", "<img src=\"p.png\" alt=\"a b c\">"),
        ("**<https://a.b>**", "<strong><a href=\"https://a.b\">https://a.b</a></strong>"),
        ("**https://a.b**", "<strong><a href=\"https://a.b\">https://a.b</a></strong>"),
        ("<span>*a*</span>", "<span><em>a</em></span>"),
    ])
    func previewNestedInlines(source: String, html: String) {
        #expect(MarkdownHTML.body(from: source) == "<p>\(html)</p>\n")
    }

    @Test("The preview keeps formatting that sits side by side apart", arguments: [
        ("**a**_b_", "<strong>a</strong><em>b</em>"),
        ("**a**b**c**", "<strong>a</strong>b<strong>c</strong>"),
        ("*a*`b`~~c~~", "<em>a</em><code>b</code><del>c</del>"),
        ("**a**`b`", "<strong>a</strong><code>b</code>"),
        ("[a](u)[b](v)", "<a href=\"u\">a</a><a href=\"v\">b</a>"),
        ("[a](u)**b**[c](v)", "<a href=\"u\">a</a><strong>b</strong><a href=\"v\">c</a>"),
        ("<https://a.b>**x**", "<a href=\"https://a.b\">https://a.b</a><strong>x</strong>"),
        ("`a``b`", "<code>a``b</code>"),
        ("`a` `b`", "<code>a</code> <code>b</code>"),
        ("![a](p.png)![b](q.png)", "<img src=\"p.png\" alt=\"a\"><img src=\"q.png\" alt=\"b\">"),
        ("**a** **b**", "<strong>a</strong> <strong>b</strong>"),
        ("*a**b**c*", "<em>a<strong>b</strong>c</em>"),
    ])
    func previewAdjacentInlines(source: String, html: String) {
        #expect(MarkdownHTML.body(from: source) == "<p>\(html)</p>\n")
    }

    @Test("Links and code take precedence over emphasis that crosses them", arguments: [
        ("*a [b*](u)", "*a <a href=\"u\">b*</a>"),
        ("[a *b](u) c*", "<a href=\"u\">a *b</a> c*"),
        ("*a `b* c`", "*a <code>b* c</code>"),
        ("**a `b** c`", "**a <code>b** c</code>"),
        ("~~a `~~` b~~", "<del>a <code>~~</code> b</del>"),
        ("[a `]` b](u)", "<a href=\"u\">a <code>]</code> b</a>"),
        ("**a <span>b** c</span>", "<strong>a <span>b</strong> c</span>"),
        ("*[a](u)*b", "*<a href=\"u\">a</a>*b"),
    ])
    func previewPrecedence(source: String, html: String) {
        #expect(MarkdownHTML.body(from: source) == "<p>\(html)</p>\n")
    }

    @Test("Formatting nests inside headings, quotes, lists, tasks and tables in the preview")
    func previewNestedBlocks() {
        #expect(MarkdownHTML.body(from: "# *a* `b` [**c**](u)")
            == "<h1><em>a</em> <code>b</code> <a href=\"u\"><strong>c</strong></a></h1>\n")
        #expect(MarkdownHTML.body(from: "> **a *b***\n> ~~c~~")
            == "<blockquote>\n<p><strong>a <em>b</em></strong>\n<del>c</del></p>\n</blockquote>\n")
        #expect(MarkdownHTML.body(from: "- **a**\n  - *b*\n    - `c`")
            == "<ul>\n<li><strong>a</strong>\n<ul>\n<li><em>b</em>\n<ul>\n<li><code>c</code></li>\n</ul></li>\n</ul></li>\n</ul>\n")
        #expect(MarkdownHTML.body(from: "- [x] **done** *now*")
            .contains("<input type=\"checkbox\" disabled checked> <strong>done</strong> <em>now</em>"))

        let quoted = MarkdownHTML.body(from: "> 1. *a*\n>    > **b**\n> 2. c\n>\n> ```\n> *x*\n> ```")
        #expect(quoted.hasPrefix("<blockquote>\n<ol>\n<li><em>a</em>\n<blockquote>\n<p><strong>b</strong></p>\n</blockquote></li>\n<li>c</li>\n</ol>\n"))
        #expect(quoted.contains("<pre><code>*x*\n</code></pre>\n</blockquote>"))

        let table = MarkdownHTML.body(from: "| **a** *b* | `c\\|d` |\n| --- | --- |\n| [~~e~~](u) | ***f*** |")
        #expect(table.contains("<th><strong>a</strong> <em>b</em></th><th><code>c|d</code></th>"))
        #expect(table.contains("<td><a href=\"u\"><del>e</del></a></td><td><em><strong>f</strong></em></td>"))
    }

    @Test("Inline tags starting a line stay in the paragraph; block tags and lone tags start HTML")
    func previewHTMLStartingLines() {
        #expect(MarkdownHTML.body(from: "<b>**a**</b> c") == "<p><b><strong>a</strong></b> c</p>\n")
        #expect(MarkdownHTML.body(from: "<kbd>K</kbd> + *x*") == "<p><kbd>K</kbd> + <em>x</em></p>\n")
        #expect(MarkdownHTML.body(from: "<div>*a*</div>") == "<div>*a*</div>\n")
        #expect(MarkdownHTML.body(from: "<span class=\"x\">\n*a*\n</span>") == "<span class=\"x\">\n*a*\n</span>\n")
        #expect(MarkdownHTML.body(from: "*a*\n<span>\nb") == "<p><em>a</em>\n<span>\nb</p>\n")
        #expect(MarkdownHTML.body(from: "*a*\n<div>\nb") == "<p><em>a</em></p>\n<div>\nb\n")
    }

    @Test("Blocks written right after one another without blank lines still separate")
    func previewAdjacentBlocks() {
        #expect(MarkdownHTML.body(from: "# A\n**b**\n## C")
            == "<h1>A</h1>\n<p><strong>b</strong></p>\n<h2>C</h2>\n")
        #expect(MarkdownHTML.body(from: "*a*\n- b\n> c")
            == "<p><em>a</em></p>\n<ul>\n<li>b</li>\n</ul>\n<blockquote>\n<p>c</p>\n</blockquote>\n")
        #expect(MarkdownHTML.body(from: "**a**\n```\n*b*\n```\n~~c~~")
            == "<p><strong>a</strong></p>\n<pre><code>*b*\n</code></pre>\n<p><del>c</del></p>\n")
        #expect(MarkdownHTML.body(from: "*a*\n***\n**b**")
            == "<p><em>a</em></p>\n<hr>\n<p><strong>b</strong></p>\n")
        #expect(MarkdownHTML.body(from: "- a\n1. b")
            == "<ul>\n<li>a</li>\n</ul>\n<ol>\n<li>b</li>\n</ol>\n")
    }

    @Test("The rich text reader stacks marks for nested formatting")
    func readerNestedInlines() {
        typealias M = MarkdownMarks
        let u = URL(string: "u")
        func spans(_ text: String) -> [MarkdownSpan] { MarkdownInlineReader.spans(text) }

        #expect(spans("***a** b*") == [
            MarkdownSpan(text: "a", marks: M(bold: true, italic: true)),
            MarkdownSpan(text: " b", marks: M(italic: true)),
        ])
        #expect(spans("***a* b**") == [
            MarkdownSpan(text: "a", marks: M(bold: true, italic: true)),
            MarkdownSpan(text: " b", marks: M(bold: true)),
        ])
        #expect(spans("*a **b** c*") == [
            MarkdownSpan(text: "a ", marks: M(italic: true)),
            MarkdownSpan(text: "b", marks: M(bold: true, italic: true)),
            MarkdownSpan(text: " c", marks: M(italic: true)),
        ])
        #expect(spans("~~a **b**~~") == [
            MarkdownSpan(text: "a ", marks: M(struckThrough: true)),
            MarkdownSpan(text: "b", marks: M(bold: true, struckThrough: true)),
        ])
        #expect(spans("**[a](u)**") == [MarkdownSpan(text: "a", marks: M(bold: true, link: u))])
        #expect(spans("[*a* b](u)") == [
            MarkdownSpan(text: "a", marks: M(italic: true, link: u)),
            MarkdownSpan(text: " b", marks: M(link: u)),
        ])
        #expect(spans("*`a`*") == [MarkdownSpan(text: "a", marks: M(italic: true, code: true))])
        #expect(spans("[`a`](u)") == [MarkdownSpan(text: "a", marks: M(code: true, link: u))])
        #expect(spans("**~~*a*~~**") == [MarkdownSpan(text: "a", marks: M(bold: true, italic: true, struckThrough: true))])
        #expect(spans("`**a**`") == [MarkdownSpan(text: "**a**", marks: M(code: true))])
    }

    @Test("The rich text reader keeps side-by-side formatting apart")
    func readerAdjacentInlines() {
        typealias M = MarkdownMarks
        func spans(_ text: String) -> [MarkdownSpan] { MarkdownInlineReader.spans(text) }

        #expect(spans("**a**_b_") == [
            MarkdownSpan(text: "a", marks: M(bold: true)),
            MarkdownSpan(text: "b", marks: M(italic: true)),
        ])
        #expect(spans("**a**b**c**") == [
            MarkdownSpan(text: "a", marks: M(bold: true)),
            MarkdownSpan(text: "b", marks: M()),
            MarkdownSpan(text: "c", marks: M(bold: true)),
        ])
        #expect(spans("*a*`b`~~c~~") == [
            MarkdownSpan(text: "a", marks: M(italic: true)),
            MarkdownSpan(text: "b", marks: M(code: true)),
            MarkdownSpan(text: "c", marks: M(struckThrough: true)),
        ])
        #expect(spans("[a](u)[b](v)") == [
            MarkdownSpan(text: "a", marks: M(link: URL(string: "u"))),
            MarkdownSpan(text: "b", marks: M(link: URL(string: "v"))),
        ])
        #expect(spans("*a [b*](u)") == [
            MarkdownSpan(text: "*a ", marks: M()),
            MarkdownSpan(text: "b*", marks: M(link: URL(string: "u"))),
        ])
        #expect(spans("*a `b* c`") == [
            MarkdownSpan(text: "*a ", marks: M()),
            MarkdownSpan(text: "b* c", marks: M(code: true)),
        ])
    }

    @Test("Nested and adjacent formatting survives a trip through rich text", arguments: [
        "**a *b* c**",
        "*a **b** c*",
        "***a** b*",
        "~~a **b** c~~",
        "**~~a~~**",
        "*`a`*",
        "**[a](https://example.com/)**",
        "[*a* **b** `c`](https://example.com/)",
        "**a**_b_",
        "**a**b**c**",
        "*a*`b`~~c~~",
        "[a](https://a.example/)[b](https://b.example/)",
        "a***b***c",
        "**a \\*\\* b**",
        "# *a* `b` **c**",
        "> **a *b***",
        "- **a**\n  - *b*",
        "| **a** | *b* |\n| --- | --- |\n| ~~c~~ | `d` |",
    ])
    func roundTripNested(source: String) {
        func characters(_ document: WordDocument) -> [MarkdownSpan] {
            let all = document.body.flatMap { block -> [Paragraph] in
                switch block {
                case .paragraph(let paragraph): [paragraph]
                case .table(let table): table.rows.flatMap(\.cells).flatMap(\.blocks).flatMap(\.paragraphs)
                default: []
                }
            }
            return all.flatMap { paragraph in
                MarkdownWriter.spans(of: paragraph.inlines).flatMap { span in
                    span.text.map { MarkdownSpan(text: String($0), marks: span.marks) }
                }
            }
        }
        let document = MarkdownReader.document(from: source)
        let written = MarkdownWriter.string(from: document)
        let reread = MarkdownReader.document(from: written)

        #expect(characters(reread) == characters(document))
        #expect(MarkdownWriter.string(from: reread) == written)
    }

    @Test("Rich text writes nested formatting back nested, not split into pieces", arguments: [
        "**a *b* c**",
        "*a **b** c*",
        "***a** b*",
        "***a* b**",
        "~~a **b** c~~",
        "**a ~~b *c*~~**",
        "*a*`b`~~c~~",
        "**a**b**c**",
        "[*a* **b**](https://example.com/)",
    ])
    func writerNests(source: String) {
        #expect(roundTrip(source) == source + "\n")
    }

    @Test("Markdown source colours nested and adjacent formatting")
    func highlightingNested() {
        let text = "**a *b* c** *d*`e`~~f~~ [**g**](h)"
        let tokens = SyntaxHighlighter.tokens(in: text, language: .markdown)
        let string = text as NSString
        let found = tokens.map { (string.substring(with: $0.range), $0.kind) }
        #expect(found.contains { $0.0.hasPrefix("**a") && $0.1 == .type })
        #expect(found.contains { $0 == ("*d*", .attribute) })
        #expect(found.contains { $0 == ("`e`", .string) })
        #expect(found.contains { $0 == ("~~f~~", .variable) })
        #expect(found.contains { $0 == ("[**g**]", .property) })
        #expect(found.contains { $0 == ("(h)", .string) })
    }

    @Test("Markdown source is coloured by its syntax")
    func highlighting() {
        let text = """
            # Head
            Sub
            ===
            ---
            > quote
            - [x] item **bold** *it* ~~del~~ `code` ``a ` b`` [l](u) ![i](p) [r][1] <https://a.b> <b>
            [1]: https://ref.example
            ```swift
            let x
            ```
            ~~~
            tilde
            ~~~
            """
        let tokens = SyntaxHighlighter.tokens(in: text, language: .markdown)
        let string = text as NSString
        let found = tokens.map { (string.substring(with: $0.range), $0.kind) }
        #expect(found.contains { $0 == ("# Head", .keyword) })
        #expect(found.contains { $0 == ("===", .keyword) })
        #expect(found.contains { $0 == ("---", .comment) })
        #expect(found.contains { $0 == (">", .comment) })
        #expect(found.contains { $0 == ("-", .tag) })
        #expect(found.contains { $0 == ("[x]", .tag) })
        #expect(found.contains { $0 == ("**bold**", .type) })
        #expect(found.contains { $0 == ("*it*", .attribute) })
        #expect(found.contains { $0 == ("~~del~~", .variable) })
        #expect(found.contains { $0 == ("`code`", .string) })
        #expect(found.contains { $0 == ("``a ` b``", .string) })
        #expect(found.contains { $0 == ("[l]", .property) })
        #expect(found.contains { $0 == ("(u)", .string) })
        #expect(found.contains { $0 == ("![i]", .property) })
        #expect(found.contains { $0 == ("[r]", .property) })
        #expect(found.contains { $0 == ("[1]", .string) })
        #expect(found.contains { $0 == ("<https://a.b>", .string) })
        #expect(found.contains { $0 == ("<b>", .tag) })
        #expect(found.contains { $0 == ("[1]", .property) })
        #expect(found.contains { $0 == (" https://ref.example", .string) })
        #expect(found.contains { $0 == ("let x", .string) })
        #expect(found.contains { $0 == ("tilde", .string) })
    }
}

