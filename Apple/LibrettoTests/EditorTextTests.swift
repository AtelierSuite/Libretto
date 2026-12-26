import Foundation
import Testing
import UIKit
@testable import Libretto
@testable import LibrettoEngine

@Suite("Editor text")
struct EditorTextTests {
    private func render(_ document: WordDocument) -> RenderedText {
        DocumentRenderer.render(document.body, context: RenderContext(document: document, scheme: .light, images: ImageStore()))
    }

    private func read(_ rendered: RenderedText, _ text: NSAttributedString? = nil) -> AttributedReader.Result {
        AttributedReader.blocks(
            from: text ?? rendered.string, finalParagraph: rendered.finalParagraph,
            trailingMarkers: rendered.trailingMarkers
        )
    }

    @Test("Text reads back as exactly the document it was rendered from")
    func roundTrip() throws {
        let document = try Fixtures.document()
        let rendered = render(document)
        let read = read(rendered)
        #expect(read.blocks == document.body)
        #expect(!read.needsRender)
    }

    @Test("Horizontal numbers stay upright in vertical text and compress only when requested")
    @MainActor func upright() throws {
        let body = """
            <w:p><w:r><w:t>年</w:t></w:r><w:r><w:rPr><w:sz w:val="48"/><w:color w:val="CC0000"/><w:eastAsianLayout w:id="1" w:vert="1"/></w:rPr><w:t>20</w:t></w:r><w:r><w:rPr><w:sz w:val="48"/><w:color w:val="0000CC"/><w:eastAsianLayout w:id="1" w:vert="1"/></w:rPr><w:t>26</w:t></w:r><w:r><w:t>月</w:t></w:r></w:p>
            <w:p><w:r><w:t>年</w:t></w:r><w:r><w:rPr><w:sz w:val="48"/><w:color w:val="CC0000"/><w:eastAsianLayout w:id="2" w:vert="1" w:vertCompress="on"/></w:rPr><w:t>20</w:t></w:r><w:r><w:rPr><w:sz w:val="48"/><w:color w:val="0000CC"/><w:eastAsianLayout w:id="2" w:vert="1" w:vertCompress="on"/></w:rPr><w:t>26</w:t></w:r><w:r><w:t>月</w:t></w:r></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        document.pageSetup.textDirection = .verticalRight
        let paragraphs = document.allParagraphs
        #expect(paragraphs.map { $0.inlines[1].rotatedCompression } == [false, true])
        let rendered = render(document)
        #expect(read(rendered).blocks == document.body)
        let page = try #require(PageSnapshots.pages(of: document).first)
        let pixels = PageSnapshots.pixels(page)
        var red = [CGPoint](), blue = [CGPoint]()
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let delta = Int(pixels[i]) - Int(pixels[i + 2])
            let point = CGPoint(x: i / 4 % page.width, y: i / 4 / page.width)
            if delta > 80 { red.append(point) }
            if delta < -80 { blue.append(point) }
        }
        let columns = Array(Set((red + blue).map(\.x))).sorted()
        let split = try #require(zip(columns, columns.dropFirst()).max { $0.1 - $0.0 < $1.1 - $1.0 })
        func bounds(_ points: [CGPoint], left: Bool) -> CGRect {
            points.filter { ($0.x <= split.0) == left }.reduce(CGRect.null) {
                $0.union(CGRect(origin: $1, size: CGSize(width: 1, height: 1)))
            }
        }
        for left in [true, false] {
            let first = bounds(red, left: left), last = bounds(blue, left: left)
            #expect(!first.isEmpty && !last.isEmpty)
            #expect(first.maxX <= last.minX)
            #expect(abs(first.midY - last.midY) < 2)
        }
        #expect(bounds(red, left: true).width < bounds(red, left: false).width * 0.8)
        rendered.string.replaceCharacters(in: NSRange(location: 0, length: 1), with: "令和")
        document.body = read(rendered).blocks
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        #expect(saved.allParagraphs.first?.inlines.map(\.plainText).joined() == "令和2026月")
        #expect(saved.allParagraphs.map { $0.inlines[1].rotatedCompression } == [false, true])
    }

    @Test("Two lines in one group by ID and preserve both run styles through edits")
    @MainActor func combinedRuns() throws {
        let body = """
            <w:p><w:r><w:t>Visit</w:t></w:r>
            <w:r><w:rPr><w:sz w:val="48"/><w:color w:val="CC0000"/>
            <w:eastAsianLayout w:id="3" w:combine="1" w:combineBrackets="round"/></w:rPr><w:t>東京</w:t></w:r>
            <w:r><w:rPr><w:sz w:val="48"/><w:color w:val="0000CC"/>
            <w:eastAsianLayout w:id="3" w:combine="on" w:combineBrackets="round"/></w:rPr><w:t>大阪</w:t></w:r>
            <w:r><w:rPr><w:sz w:val="48"/><w:eastAsianLayout w:id="4" w:combine="true"/></w:rPr><w:t>𠮷野家</w:t></w:r>
            <w:r><w:rPr><w:eastAsianLayout w:id="5" w:combine="0"/></w:rPr><w:t>today</w:t></w:r></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let runs = try #require(document.allParagraphs.first?.inlines)
        try #require(runs.count == 4)
        #expect(runs[1].combinedBrackets == "()")
        #expect(runs[1].combinedRows?.map { $0.map(\.text).joined() } == ["東京", "大阪"])
        #expect(runs[2].combinedRows?.map { $0.map(\.text).joined() } == ["𠮷野", "家"])
        #expect(runs[3].combinedRows == nil)
        let rendered = render(document)
        #expect(read(rendered).blocks == document.body)
        let image = try #require((rendered.string.attribute(.attachment, at: 5, effectiveRange: nil) as? NSTextAttachment)?.image?.cgImage)
        let pixels = PageSnapshots.pixels(image)
        var red = [Int](), blue = [Int]()
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let y = i / 4 / image.width
            let difference = Int(pixels[i]) - Int(pixels[i + 2])
            if difference > 80 && y < image.height / 2 { red.append(y) }
            if difference < -80 { blue.append(y) }
        }
        #expect(red.count > 10 && blue.count > 10)
        #expect((red.max() ?? image.height) < (blue.min() ?? 0))
        rendered.string.replaceCharacters(in: NSRange(location: 0, length: 5), with: "See")
        document.body = read(rendered).blocks
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let after = try #require(saved.allParagraphs.first)
        #expect(after.inlines.map(\.plainText).joined() == "See東京大阪𠮷野家today")
        #expect(after.inlines[1].combinedRows == runs[1].combinedRows)
    }

    @Test("Emphasis marks print on the intended side of the text without adding characters")
    @MainActor func emphasis() throws {
        for mark in ["dot", "circle", "comma", "underDot", "none"] {
            let body = """
                <w:p><w:r><w:rPr><w:sz w:val="60"/><w:color w:val="CC0000"/><w:em w:val="\(mark)"/></w:rPr>
                <w:t>東 京。</w:t></w:r></w:p>
                """
            let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
            let rendered = render(document)
            #expect(rendered.string.string == "東 京。")
            #expect(read(rendered).blocks == document.body)
            let page = try #require(PageSnapshots.pages(of: document).first)
            let pixels = PageSnapshots.pixels(page)
            var bands: [ClosedRange<Int>] = []
            func ink(_ x: Int, _ y: Int) -> Bool {
                let i = 4 * (y * page.width + x)
                return Int(pixels[i]) - Int(pixels[i + 2]) > 80
            }
            for y in 0..<min(180, page.height) {
                if (0..<page.width).contains(where: { ink($0, y) }) {
                    if let last = bands.last, last.upperBound + 1 == y { bands[bands.count - 1] = last.lowerBound...y }
                    else { bands.append(y...y) }
                }
            }
            if mark == "none" {
                #expect(bands.count == 1)
                continue
            }
            try #require(bands.count == 2)
            let marks = bands[mark == "underDot" ? 1 : 0]
            #expect(marks.count < 12)
            let columns = (0..<page.width).filter { x in marks.contains { ink(x, $0) } }
            let starts = columns.filter { !columns.contains($0 - 1) }
            #expect(starts.count == 2)
            let center = try #require(starts.first) + columns.count / 4
            let middle = (marks.lowerBound + marks.upperBound) / 2
            if mark == "circle" { #expect(!ink(center, middle)) }
            if mark == "dot" || mark == "underDot" { #expect(ink(center, middle)) }
        }
    }

    @Test("Word phonetic guides print above their base text and survive nearby edits")
    @MainActor func phoneticGuide() throws {
        let body = """
            <w:p><w:r><w:t>Visit</w:t></w:r><w:r><w:ruby>
            <w:rubyPr><w:rubyAlign w:val="center"/><w:hps w:val="20"/><w:hpsRaise w:val="48"/><w:hpsBaseText w:val="48"/><w:lid w:val="ja-JP"/></w:rubyPr>
            <w:rt><w:r><w:rPr><w:color w:val="CC0000"/></w:rPr><w:t>とう</w:t></w:r><w:r><w:t>きょう</w:t></w:r></w:rt>
            <w:rubyBase><w:r><w:rPr><w:color w:val="0000CC"/></w:rPr><w:t>東京</w:t></w:r></w:rubyBase>
            </w:ruby></w:r><w:r><w:t>today</w:t></w:r></w:p>
            """
        var document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let paragraph = try #require(document.allParagraphs.first)
        #expect(paragraph.inlines.map(\.plainText).joined() == "Visit東京today")
        let guide = try #require(paragraph.inlines[1].ruby)
        #expect(guide.reading == "とうきょう")
        #expect(guide.baseStyle.fontSize == 48)
        #expect(guide.readingStyle.fontSize == 20)
        let rendered = render(document)
        #expect(read(rendered).blocks == document.body)
        let page = try #require(PageSnapshots.pages(of: document).first)
        let pixels = PageSnapshots.pixels(page)
        var red = [Int](), blue = [Int]()
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let contrast = Int(pixels[index]) - Int(pixels[index + 2])
            if contrast > 60 { red.append(index / 4 / page.width) }
            if contrast < -60 { blue.append(index / 4 / page.width) }
        }
        #expect(red.count > 10 && blue.count > 20)
        #expect((red.max() ?? page.height) < (blue.min() ?? 0))
        rendered.string.replaceCharacters(in: NSRange(location: 0, length: 5), with: "See")
        document.body = read(rendered).blocks
        let saved = try DOCXReader.document(from: DOCXWriter.data(from: document))
        let after = try #require(saved.allParagraphs.first)
        #expect(after.inlines.map(\.plainText).joined() == "See東京today")
        #expect(after.inlines[1].ruby == guide)
    }

    @Test("Automatic East Asian spacing crosses runs and preserves the original text and tracking")
    func scriptSpacing() throws {
        let body = """
            <w:p><w:pPr><w:autoSpaceDE/><w:autoSpaceDN w:val="0"/></w:pPr>
            <w:r><w:rPr><w:sz w:val="32"/><w:spacing w:val="20"/></w:rPr><w:t>東</w:t></w:r>
            <w:r><w:rPr><w:b/><w:sz w:val="32"/></w:rPr><w:t>ABC京1年。A</w:t></w:r></w:p>
            <w:p><w:pPr><w:autoSpaceDN/></w:pPr><w:r><w:rPr><w:sz w:val="32"/></w:rPr><w:t>𠮷23年A</w:t></w:r></w:p>
            """
        let document = try DOCXReader.document(fromParts: Fixtures.parts(body: body))
        let rendered = render(document)
        let text = rendered.string
        #expect(text.string == "東ABC京1年。A\n𠮷23年A")
        func spacing(_ index: Int) -> CGFloat {
            text.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat ?? 0
        }
        #expect(spacing(0) == 3)
        #expect(spacing(3) == 2)
        #expect(spacing(4) == 0)
        #expect(spacing(5) == 0)
        #expect(spacing(7) == 0)
        #expect(spacing(10) == 2)
        #expect(spacing(12) == 0)
        #expect(spacing(13) == 2)
        #expect(spacing(14) == 0)
        #expect(read(rendered).blocks == document.body)
    }

    @Test("Typing changes only the paragraph typed in")
    func typing() throws {
        let document = try Fixtures.document()
        let rendered = render(document)
        let text = NSMutableAttributedString(attributedString: rendered.string)
        let location = (text.string as NSString).range(of: "Second item").location
        let attributes = text.attributes(at: location, effectiveRange: nil)
        text.insert(NSAttributedString(string: "Very ", attributes: attributes), at: location)

        let blocks = read(rendered, text).blocks
        #expect(blocks.count == document.body.count)
        guard case .paragraph(let edited) = blocks[3] else {
            Issue.record("not the block expected")
            return
        }
        #expect(edited.plainText == "Very Second item")
        #expect(edited.inlines != edited.originalInlines)
        for index in blocks.indices where index != 3 {
            #expect(blocks[index] == document.body[index])
        }
    }

    @Test("Splitting a paragraph leaves its section break with the second half")
    func splitting() throws {
        let document = try Fixtures.document()
        let rendered = render(document)
        let text = NSMutableAttributedString(attributedString: rendered.string)
        let location = (text.string as NSString).range(of: "Appendix").location + 3
        text.insert(NSAttributedString(string: "\n", attributes: text.attributes(at: location, effectiveRange: nil)), at: location)

        let blocks = read(rendered, text).blocks
        guard case .paragraph(let first) = blocks[6], case .paragraph(let second) = blocks[7] else {
            Issue.record("the paragraph did not split")
            return
        }
        #expect(first.plainText == "App")
        #expect(second.plainText == "endix")
        #expect(first.id != second.id)
        #expect(!(first.preservedPropertiesXML ?? "").contains("sectPr"))
        #expect((second.preservedPropertiesXML ?? "").contains("sectPr"))
    }

    @Test("Deleting a table's row takes it out of the table")
    func deletingRows() throws {
        let document = try Fixtures.document()
        let rendered = render(document)
        let text = NSMutableAttributedString(attributedString: rendered.string)
        var rows: [NSRange] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value is BlockAttachment { rows.append(range) }
        }
        #expect(rows.count == 2)
        // The second row, and the line break before it.
        text.deleteCharacters(in: NSRange(location: rows[1].location - 1, length: 2))

        let read = read(rendered, text)
        guard case .table(let table) = read.blocks[4] else {
            Issue.record("not the block expected")
            return
        }
        #expect(table.rows.count == 1)
        #expect(read.needsRender)
    }

    @Test("Page breaks and pictures keep their places")
    func specialCharacters() throws {
        let document = try Fixtures.document()
        let string = render(document).string.string
        #expect(string.contains(TextCharacters.pageBreak))
        #expect(string.components(separatedBy: TextCharacters.attachment).count - 1 == 2)
    }

    @Test("Text lays out in pages that break where the document breaks them")
    func pagination() throws {
        let document = try Fixtures.document()
        let geometry = PageGeometry(setup: document.pageSetup, gap: 20)
        let storage = NSTextStorage(attributedString: render(document).string)
        let layoutManager = PageLayoutManager(geometry: geometry)
        layoutManager.styles = document.styles
        let container = NSTextContainer()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        let pages = layoutManager.layOutPages(in: container, startingWith: 1)
        #expect(pages == 2)

        // The paragraph after the page break starts the second page.
        let location = (storage.string as NSString).range(of: "Appendix").location
        let glyph = layoutManager.glyphIndexForCharacter(at: location)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        #expect(geometry.page(containing: line.minY) == 1)
        #expect(line.minY - layoutManager.geometry.textTop(1) < 1)
    }

    @Test("A PDF has a page per page, each section's at its own size")
    func pdf() throws {
        let data = PDFExporter.data(from: try Fixtures.document())
        #expect(data.starts(with: Array("%PDF".utf8)))
        let pdf = try #require(CGPDFDocument(CGDataProvider(data: data as CFData)!))
        // The page break, then the section break after the appendix's heading.
        #expect(pdf.numberOfPages == 3)
        let sizes = (1...3).map { pdf.page(at: $0)?.getBoxRect(.mediaBox).size }
        #expect(sizes[1].map { abs($0.width - 595.3) < 1 && abs($0.height - 841.9) < 1 } == true)
        #expect(sizes[2] == CGSize(width: 612, height: 792))
    }

    @Test func mobilePictureControls() throws {
        var doc = WordDocument()
        let data = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC"))
        doc.package.addedMedia["photo"] = .init(path: "word/media/photo.png", data: data, fileExtension: "png", contentType: "image/png")
        var image = InlineImage(relationshipID: "photo", width: 240, height: 120)
        image.altText = "Portrait"
        var control = Inline(.paragraphChild(xml: "<w:sdt/>", display: "\u{FFFC}"))
        control.displayImage = image
        var hidden = control
        hidden.format.style.isHidden = true
        let paragraph = Paragraph(inlines: [control, hidden, Inline(.text("Name"))])
        let row = TableRow(cells: [TableCell(blocks: [.paragraph(paragraph)])])
        doc.body = [.paragraph(paragraph), .table(Table(rows: [row], gridColumns: [3000], hasBorders: false))]
        let items = MobileLayout(document: doc, scheme: .light).items
        try #require(items.count == 3)
        guard case .image(_, let width, let label, .center) = items[0].content,
              case .paragraph(let text) = items[1].content, case .text(let name) = text.text.pieces.first,
              case .table(let table) = items[2].content,
              case .picture(let thumbnail, let description) = table.rows[0][0].pieces.first else {
            Issue.record("Missing form picture")
            return
        }
        #expect(width == 240 && label == "Portrait")
        #expect(String(name.characters) == "Name")
        #expect(table.rows[0][0].pieces.count == 2)
        #expect(description == "Portrait" && thumbnail.size == CGSize(width: 96, height: 48))
    }

    @Test("The reader lays every block out, and makes one space of many")
    func mobileLayout() throws {
        var document = try Fixtures.document()
        document.body.insert(contentsOf: [.paragraph(Paragraph()), .paragraph(Paragraph())], at: 1)
        let items = MobileLayout(document: document, scheme: .light).items
        let spacers = items.filter { if case .spacer = $0.content { return true } else { return false } }
        let tables = items.filter { if case .table = $0.content { return true } else { return false } }
        // The page-break paragraph is empty to a reader, so it makes a space too.
        #expect(spacers.count == 2)
        #expect(tables.count == 1)
    }
}

@Suite("Editor text, beyond the Basic Multilingual Plane")
struct AstralTextTests {
    @Test("Emoji and mathematical letters read back whole")
    func astral() {
        let document = { () -> WordDocument in
            var document = WordDocument()
            let bookmark = Inline(.paragraphChild(xml: "<w:bookmarkStart w:id=\"0\" w:name=\"a\"/>", display: nil))
            document.body = [.paragraph(Paragraph(inlines: [
                Inline(.text("Smile 😀, math ")), bookmark, Inline(.text("𝑆, flag 🇯🇵.")),
            ]))]
            return document
        }()
        let rendered = DocumentRenderer.render(
            document.body, context: RenderContext(document: document, scheme: .light, images: ImageStore())
        )
        let read = AttributedReader.blocks(
            from: rendered.string, finalParagraph: rendered.finalParagraph, trailingMarkers: rendered.trailingMarkers
        )
        // A marker riding on a character made of two UTF-16 units included.
        #expect(read.blocks == document.body)
        #expect(read.blocks.first?.paragraphs.first?.plainText == "Smile 😀, math 𝑆, flag 🇯🇵.")
    }
}
