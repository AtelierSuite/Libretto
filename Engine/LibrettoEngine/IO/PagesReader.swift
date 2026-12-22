#if canImport(CoreText)
import CoreText
#endif
import Foundation
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

/// Reads a Pages document into a new word-processing document. The Pages
/// file is kept, with where the body's content came from, for `PagesWriter`
/// to save edits back into it.
///
/// The body text comes across with its paragraph and character formatting,
/// lists, links, inline pictures, shapes and tables, footnotes, and the
/// page's size, margins, headers and footers. Pictures, shapes and text boxes
/// placed on a page float where they sit on it, in a page layout document
/// and a word-processing one alike.
///
/// Documents from Pages '09 and before, which are XML, are read by `Pages09Reader`.
public enum PagesReader: Sendable {
    /// Reads a document saved as a single file, which is a ZIP of the package.
    public static func document(from data: Data) throws -> WordDocument {
        let files: [String: Data]
        do {
            files = try ZipArchive.entries(in: data, including: IWorkArchive.isRead)
        } catch ZipError.unsupportedCompression {
            // Pages '09 stores a password-protected document's files encrypted,
            // under a compression method of its own.
            throw IWorkError.passwordProtected
        }
        var document = try document(fromFiles: files)
        // What was left unread is still saved back.
        document.pagesSource?.original = .archive(data)
        return document
    }

    /// Reads a document saved as a package, by its files' paths within it.
    public static func document(fromFiles original: [String: Data]) throws -> WordDocument {
        let files = try unwrapped(original)
        // Pages since 2013 keeps a password-protected document's archives
        // encrypted, with the password's verifier alongside.
        if files.keys.contains(where: { $0.hasPrefix(".iwpv") }) { throw IWorkError.passwordProtected }
        var document: WordDocument
        if let index = try Pages09Reader.index(in: files) {
            document = try Pages09Reader.document(fromIndex: index, files: files)
        } else {
            document = try self.document(from: IWorkArchive(files: files))
        }
        var source = document.pagesSource ?? PagesSource(original: .files(original))
        source.original = .files(original)
        document.pagesSource = source
        return document
    }

    /// The package's files as the readers expect them: out of the folder a
    /// ZIP may hold the package in, and with the archives of a Pages 5
    /// package, which keeps them zipped in `Index.zip`, alongside the rest.
    public static func unwrapped(_ files: [String: Data]) throws -> [String: Data] {
        var files = files
        let folders = Set(files.keys.map { $0.prefix { $0 != "/" } })
        if folders.count == 1, let folder = folders.first, folder.hasSuffix(".pages"),
           files.keys.allSatisfy({ $0.hasPrefix(folder + "/") || $0 == folder }) {
            files = Dictionary(
                files.compactMap { path, data in
                    let inner = String(path.dropFirst(folder.count + 1))
                    return inner.isEmpty ? nil : (inner, data)
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        if let index = files.removeValue(forKey: "Index.zip") {
            files.merge(try ZipArchive.entries(in: index)) { existing, _ in existing }
        }
        return files
    }

    public static func document(from archive: IWorkArchive) throws -> WordDocument {
        guard let root = archive.objects(ofType: Types.document).first?.object.message else {
            throw IWorkError.notAnIWorkDocument
        }
        var converter = PagesConverter(archive: archive)
        var document = converter.convert(root)
        let storage = root.reference(4)
        if archive[storage]?.type == Types.storage || (converter.isPageLayout && !root.has(4)) {
            var body = converter.body
            let authors = archive.objects(ofType: 213)
            let highlights = archive[storage]?.message.message(23)?.messages(1).compactMap { $0.reference(2) } ?? []
            let records = Set(body.commentRecords.values)
            if authors.count == 1, highlights.count == body.comments.count, Set(highlights) == Set(body.comments.keys),
               records.count == document.comments.count,
               highlights.allSatisfy({ archive[$0]?.type == 2013 }),
               records.allSatisfy({ id in
                   guard let record = archive[id], record.type == 3056 else { return false }
                   return record.message.messages(4).allSatisfy { records.contains($0.uint(1)) }
               }) {
                body.authorStorage = authors[0].identifier
            }
            if let metadata = archive.objects(ofType: 11006).first?.object.message {
                let assets = Set(metadata.messages(4).map { $0.uint(1) })
                var references: [String: Set<UInt64>] = [:]
                for component in metadata.messages(3) {
                    guard let name = component.string(3) ?? component.string(2) else { continue }
                    references["Index/\(name).iwa"] = Set(component.messages(7).map { $0.uint(1) })
                }
                let uses = Dictionary(grouping: body.pictureObjects.values, by: { $0 })
                let masks = archive.objects(ofType: Types.image).compactMap { $0.object.message.reference(5) }
                let maskUses = Dictionary(grouping: masks, by: { $0 })
                for (key, id) in body.pictureObjects {
                    guard uses[id]?.count == 1, let path = archive.locations[id],
                          let picture = archive[id]?.message, let component = references[path],
                          !picture.has(5) || archive[picture.reference(5)]?.type == Types.mask,
                          ![2, 6, 8].contains(where: picture.has) else { continue }
                    let data = PagesPicture.assets(in: picture)
                    guard !data.isEmpty, data.count == PagesPicture.dataFields.count(where: picture.has),
                          data.allSatisfy({ assets.contains($0) && component.contains($0) }) else { continue }
                    body.replaceablePictures.insert(key)
                    if let maskID = picture.reference(5) {
                        guard maskUses[maskID]?.count == 1, let mask = archive[maskID]?.message.message(1)?.message(1),
                              mask.float(4) ?? 0 == 0 else { continue }
                    }
                    body.croppablePictures.insert(key)
                }
            }
            body.isPageLayout = converter.isPageLayout
            body.storage = storage
            body.original = PagesOriginal(document)
            document.pagesSource = PagesSource(original: .files(archive.files), body: body)
        }
        return document
    }

    /// The message types the reader knows, by their registry numbers.
    public enum Types: Sendable {
        public static let document: UInt32 = 10000
        public static let pageMaster: UInt32 = 10143
        public static let section: UInt32 = 10011
        public static let documentSettings: UInt32 = 10012
        public static let storage: UInt32 = 2001
        public static let drawableAttachment: UInt32 = 2003
        public static let footnoteAttachment: UInt32 = 2008
        public static let hyperlink: UInt32 = 2032
        public static let bookmark: UInt32 = 2035
        public static let pageNumber: UInt32 = 2043
        public static let characterStyle: UInt32 = 2021
        public static let paragraphStyle: UInt32 = 2022
        public static let listStyle: UInt32 = 2023
        public static let chart: UInt32 = 5021
        public static let image: UInt32 = 3005
        public static let mask: UInt32 = 3006
        public static let group: UInt32 = 3008
        public static let shapeInfo: UInt32 = 2011
        public static let tableInfo: UInt32 = 6000
        public static let tableModel: UInt32 = 6001
    }
}

// MARK: - Number formats

/// How Pages shows a number: a `TSK.FormatStructArchive`, or the number
/// format of a Pages '09 cell style. Types Libretto does not show, such as
/// dates, durations and fractions, show the number as it is.
public struct PagesNumberFormat: Hashable, Sendable {
    public enum Kind: Sendable {
        case automatic, number, currency, percentage
    }

    public var kind: Kind
    /// Places after the point; `nil` for as many as the number has.
    public var decimalPlaces: Int?
    public var currencyCode: String?
    public var showsThousandsSeparator = false
    /// Negative numbers in brackets, rather than after a minus sign.
    public var bracketsNegatives = false
    /// The currency symbol set apart from the amount, as accountants do.
    public var isAccounting = false

    public init(
        kind: Kind, decimalPlaces: Int? = nil, currencyCode: String? = nil, showsThousandsSeparator: Bool = false,
        bracketsNegatives: Bool = false, isAccounting: Bool = false
    ) {
        self.kind = kind
        self.decimalPlaces = decimalPlaces
        self.currencyCode = currencyCode
        self.showsThousandsSeparator = showsThousandsSeparator
        self.bracketsNegatives = bracketsNegatives
        self.isAccounting = isAccounting
    }

    /// The kind both formats number: 256 a number, 257 currency, 258 a percentage.
    public static func kind(_ type: Int) -> Kind {
        switch type {
        case 256: .number
        case 257: .currency
        case 258: .percentage
        default: .automatic
        }
    }

    /// From a `TSK.FormatStructArchive`, whose 253 places means as many as the number has.
    public init(_ format: ProtoMessage) {
        let places = format.optionalUInt(2).map { Int(clamping: $0) }
        self.init(
            kind: Self.kind(Int(clamping: format.uint(1))), decimalPlaces: places == 253 ? nil : places,
            currencyCode: format.string(3), showsThousandsSeparator: format.bool(5) == true,
            bracketsNegatives: [2, 3].contains(format.uint(4)), isAccounting: format.bool(6) == true
        )
    }

    public func text(_ value: Double, locale: Locale) -> String {
        guard kind != .automatic, value.isFinite else { return PagesConverter.numberText(value) }
        let (formatter, symbol) = PagesNumberFormatterCache.shared.formatter(for: self, locale: locale)
        var text = formatter.string(from: NSNumber(value: abs(value))) ?? PagesConverter.numberText(abs(value))
        if let symbol { text = symbol + " " + text }
        guard value < 0 else { return text }
        return bracketsNegatives ? "(\(text))" : "-" + text
    }

    /// A formatter for numbers in the format, and the currency symbol an accounting format sets apart.
    fileprivate func formatter(locale: Locale) -> (NumberFormatter, String?) {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = kind == .percentage ? .percent : kind == .currency && !isAccounting ? .currency : .decimal
        if kind == .currency { formatter.currencyCode = currencyCode ?? locale.currency?.identifier ?? "USD" }
        formatter.usesGroupingSeparator = showsThousandsSeparator
        formatter.minimumFractionDigits = decimalPlaces ?? 0
        formatter.maximumFractionDigits = decimalPlaces ?? 15
        guard kind == .currency, isAccounting else { return (formatter, nil) }
        let symbol = NumberFormatter()
        symbol.locale = locale
        symbol.numberStyle = .currency
        symbol.currencyCode = formatter.currencyCode
        return (formatter, symbol.currencySymbol)
    }
}

/// Formatters for the number formats of a document's cells, as making one for every cell is slow.
private final class PagesNumberFormatterCache: @unchecked Sendable {
    static let shared = PagesNumberFormatterCache()
    private let lock = NSLock()
    private var formatters: [String: [PagesNumberFormat: (NumberFormatter, String?)]] = [:]

    func formatter(for format: PagesNumberFormat, locale: Locale) -> (NumberFormatter, String?) {
        lock.lock()
        defer { lock.unlock() }
        if let known = formatters[locale.identifier]?[format] { return known }
        let made = format.formatter(locale: locale)
        formatters[locale.identifier, default: [:]][format] = made
        return made
    }
}

// MARK: - Styles

/// Character formatting from a `TSWP.CharacterStylePropertiesArchive`; `nil` inherits.
public struct PagesCharacterProperties: Sendable {
    public var isBold: Bool?
    public var isItalic: Bool?
    public var fontSize: Double?
    public var fontName: String?
    /// `.some(nil)` is the automatic colour.
    public var colorHex: String??
    public var verticalPosition: Int?
    public var underline: Int?
    public var strikethrough: Int?
    public var capitalization: Int?
    public var baselineShift: Double?

    public init() {}

    public init(_ message: ProtoMessage) {
        isBold = message.bool(1)
        isItalic = message.bool(2)
        fontSize = message.float(3)
        if message.bool(4) != true { fontName = message.string(5).flatMap { $0.isEmpty ? nil : $0 } }
        if message.bool(6) == true {
            colorHex = .some(nil)
        } else if let color = message.message(7) {
            colorHex = .some(PagesConverter.hex(color))
        }
        verticalPosition = message.optionalUInt(10).map { Int(clamping: $0) }
        underline = message.optionalUInt(11).map { Int(clamping: $0) }
        strikethrough = message.optionalUInt(12).map { Int(clamping: $0) }
        capitalization = message.optionalUInt(13).map { Int(clamping: $0) }
        baselineShift = message.float(14)
    }

    public func overlaid(with other: PagesCharacterProperties) -> PagesCharacterProperties {
        var result = self
        result.isBold = other.isBold ?? isBold
        result.isItalic = other.isItalic ?? isItalic
        result.fontSize = other.fontSize ?? fontSize
        result.fontName = other.fontName ?? fontName
        result.colorHex = other.colorHex ?? colorHex
        result.verticalPosition = other.verticalPosition ?? verticalPosition
        result.underline = other.underline ?? underline
        result.strikethrough = other.strikethrough ?? strikethrough
        result.capitalization = other.capitalization ?? capitalization
        result.baselineShift = other.baselineShift ?? baselineShift
        return result
    }

    public var runStyle: RunStyle {
        var style = RunStyle()
        style.fontName = fontName.map(PagesConverter.familyName)
        style.fontSize = fontSize.map { Int(rounding: $0 * 2) }
        // A bold or italic typeface, such as Helvetica-Bold, is bold or italic itself.
        let traits = fontName.map(PagesConverter.fontTraits) ?? (isBold: false, isItalic: false)
        style.isBold = isBold == true || traits.isBold ? true : nil
        style.isItalic = isItalic == true || traits.isItalic ? true : nil
        if let colorHex, let hex = colorHex, hex != "000000" { style.colorHex = hex }
        switch verticalPosition {
        case 1: style.verticalAlignment = .superscript
        case 2: style.verticalAlignment = .subscript
        default: break
        }
        switch underline {
        case 1: style.underline = true
        case 2: style.underline = true; style.underlineStyle = "double"
        case 3: style.underline = true; style.underlineStyle = "wave"
        default: break
        }
        switch strikethrough {
        case 1: style.isStruckThrough = true
        case 2, 3: style.isDoubleStruckThrough = true
        default: break
        }
        switch capitalization {
        case 1: style.allCaps = true
        case 2: style.smallCaps = true
        default: break
        }
        if let baselineShift, baselineShift != 0, style.verticalAlignment == nil {
            style.position = Int(rounding: baselineShift * 2)
        }
        return style
    }
}

/// Paragraph formatting from a `TSWP.ParagraphStylePropertiesArchive`, in points; `nil` inherits.
public struct PagesParagraphProperties: Sendable {
    public var alignment: Int?
    public var firstLineIndent: Double?
    public var leftIndent: Double?
    public var rightIndent: Double?
    public var spaceBefore: Double?
    public var spaceAfter: Double?
    public var lineSpacing: LineSpacing?
    /// Points between one line and the next, which Word has no way to say:
    /// the line is made as tall as its text and the gap.
    public var lineGap: Double?
    public var keepLinesTogether: Bool?
    public var keepWithNext: Bool?
    public var pageBreakBefore: Bool?
    public var widowControl: Bool?
    public var tabStops: [TabStop]?
    /// `.some(nil)` is no fill.
    public var fillHex: String??
    /// Zero for the top level; `nil` for body text.
    public var outlineLevel: Int??

    public init() {}

    public init(_ message: ProtoMessage) {
        alignment = message.optionalUInt(1).map { Int(clamping: $0) }
        if message.bool(5) == true {
            fillHex = .some(nil)
        } else if let fill = message.message(6) {
            fillHex = .some(fill.float(6) == 0 ? nil : PagesConverter.hex(fill))
        }
        firstLineIndent = message.float(7)
        keepLinesTogether = message.bool(9)
        keepWithNext = message.bool(10)
        leftIndent = message.float(11)
        if let spacing = message.message(13), let amount = spacing.float(2) {
            switch spacing.uint(1) {
            case 0: lineSpacing = LineSpacing(line: Int(rounding: amount * 240), rule: .auto)
            case 1, 4: lineSpacing = LineSpacing(line: Int(rounding: amount * 20), rule: .atLeast)
            case 2: lineSpacing = LineSpacing(line: Int(rounding: amount * 20), rule: .exact)
            case 3: lineGap = amount
            default: break
            }
        }
        pageBreakBefore = message.bool(14)
        rightIndent = message.float(19)
        spaceAfter = message.float(20)
        spaceBefore = message.float(21)
        if let tabs = message.message(25) {
            // A `TSWP.TabsArchive`: each stop's place, how text lines up at it, and what leads up to it.
            tabStops = tabs.messages(1).compactMap { tab in
                guard let position = tab.float(1) else { return nil }
                let alignments: [TabStop.Alignment] = [.left, .center, .right, .decimal]
                let leaders = [".": "dot", "-": "hyphen", "_": "underscore", "\u{00B7}": "middleDot"]
                return TabStop(
                    position: Int(rounding: position * 20),
                    alignment: alignments.indices.contains(Int(clamping: tab.uint(2))) ? alignments[Int(clamping: tab.uint(2))] : .left,
                    leader: tab.string(3).flatMap { leaders[$0.trimmingCharacters(in: .whitespaces)] }
                )
            }
        }
        widowControl = message.bool(26)
        if let level = message.optionalUInt(27) {
            outlineLevel = .some(level < 9 ? Int(level) : nil)
        }
    }

    public func overlaid(with other: PagesParagraphProperties) -> PagesParagraphProperties {
        var result = self
        result.alignment = other.alignment ?? alignment
        result.firstLineIndent = other.firstLineIndent ?? firstLineIndent
        result.leftIndent = other.leftIndent ?? leftIndent
        result.rightIndent = other.rightIndent ?? rightIndent
        result.spaceBefore = other.spaceBefore ?? spaceBefore
        result.spaceAfter = other.spaceAfter ?? spaceAfter
        if other.lineSpacing != nil || other.lineGap != nil {
            result.lineSpacing = other.lineSpacing
            result.lineGap = other.lineGap
        }
        result.keepLinesTogether = other.keepLinesTogether ?? keepLinesTogether
        result.keepWithNext = other.keepWithNext ?? keepWithNext
        result.pageBreakBefore = other.pageBreakBefore ?? pageBreakBefore
        result.widowControl = other.widowControl ?? widowControl
        result.tabStops = other.tabStops ?? tabStops
        result.fillHex = other.fillHex ?? fillHex
        result.outlineLevel = other.outlineLevel ?? outlineLevel
        return result
    }

    /// The spacing of lines of text at a size, in points; a gap between
    /// lines is added to a line as tall as the text, as fonts usually make it.
    public func lineSpacing(fontSize: Double?) -> LineSpacing? {
        guard let lineGap else { return lineSpacing }
        return LineSpacing(line: Int(rounding: ((fontSize ?? 12) * 1.2 + lineGap) * 20), rule: .atLeast)
    }

    public var paragraphProperties: ParagraphProperties {
        var properties = ParagraphProperties()
        switch alignment {
        case 1: properties.alignment = .trailing
        case 2: properties.alignment = .center
        case 3: properties.alignment = .justified
        default: break
        }
        func twips(_ points: Double?) -> Int? {
            points.map { Int(rounding: $0 * 20) }
        }
        let left = leftIndent ?? 0
        if left != 0 { properties.indentLeft = twips(left) }
        if let rightIndent, rightIndent != 0 { properties.indentRight = twips(rightIndent) }
        // Pages measures the first line from the margin; Word, from the other lines.
        if let firstLineIndent, firstLineIndent != left { properties.indentFirstLine = twips(firstLineIndent - left) }
        properties.spacingBefore = twips(spaceBefore)
        properties.spacingAfter = twips(spaceAfter)
        properties.lineSpacing = lineSpacing(fontSize: nil)
        properties.keepLines = keepLinesTogether == true ? true : nil
        properties.keepNext = keepWithNext == true ? true : nil
        properties.pageBreakBefore = pageBreakBefore == true ? true : nil
        properties.widowControl = widowControl
        if let tabStops, !tabStops.isEmpty { properties.tabStops = tabStops }
        if let fillHex, let hex = fillHex { properties.shadingHex = hex }
        if let outlineLevel, let level = outlineLevel {
            properties.outlineLevel = level
            let headings: [ParagraphStyleChoice] = [.heading1, .heading2, .heading3]
            if headings.indices.contains(level) { properties.styleID = headings[level].defaultID }
        }
        return properties
    }
}

/// The styles of the body's plain paragraphs, counted, for the one most of
/// the text is set in to become the Normal style.
public struct PagesStyleTally<Key: Hashable> {
    private var entries: [Key: (order: Int, count: Int, style: (PagesParagraphProperties, PagesCharacterProperties))] = [:]

    public mutating func add(_ key: Key, _ style: @autoclosure () -> (PagesParagraphProperties, PagesCharacterProperties)) {
        if entries[key] != nil {
            entries[key]!.count += 1
        } else {
            entries[key] = (entries.count, 1, style())
        }
    }

    /// The style most paragraphs are in; of those as common, the first met.
    public var mostUsed: (PagesParagraphProperties, PagesCharacterProperties)? {
        entries.values.max { ($0.count, -$0.order) < ($1.count, -$1.order) }?.style
    }

    public init() {}
}

// MARK: - Conversion

public struct PagesConverter {
    public let archive: IWorkArchive
    public var document: WordDocument = {
        var document = WordDocument()
        document.importedFormat = .pages
        document.styles.collapsesParagraphSpacing = false
        return document
    }()

    private var paragraphStyles: [UInt64: (PagesParagraphProperties, PagesCharacterProperties)] = [:]
    private var characterStyles: [UInt64: PagesCharacterProperties] = [:]
    /// The fill each cell style gives, by its identifier.
    private var cellFills: [UInt64: String??] = [:]
    /// The format of text in a paragraph style and a character style, by their identifiers.
    private var runFormats: [[UInt64?]: RunFormat] = [:]
    /// The list each list style became, by the list style's identifier; `nil` for no list.
    private var lists: [UInt64: Int?] = [:]
    /// The list each list style's paragraphs are being numbered in, by the
    /// list style's identifier, once a paragraph has been.
    private var numberingInUse: [UInt64: Int] = [:]
    /// The link each hyperlink field became, by its identifier; `nil` for none.
    private var links: [UInt64: Hyperlink?] = [:]
    /// The tracked change each `TSWP.ChangeArchive` became, by its identifier.
    private var revisions: [UInt64: Revision] = [:]
    /// The comment each highlight became, by its identifier; `nil` for none.
    private var comments: [UInt64: String?] = [:]
    private var replies: [String: [String]] = [:]
    /// How deep in text storages the conversion is: one in the body, more in its tables.
    private var storageDepth = 0
    /// The formatting of the body's first plain paragraph, and of its first
    /// heading of each level, which become the Normal and heading styles.
    private var bodyStyles = PagesStyleTally<UInt64?>()
    private var headingStyles: [Int: (PagesParagraphProperties, PagesCharacterProperties)] = [:]
    /// Whether the body's text is being read, whose section breaks end sections.
    private var readingBody = false
    /// The body's paragraphs that end a section, by their index among the
    /// blocks, with the index of the section break in the text.
    private var activeDrawables: Set<UInt64> = []
    private var sectionBreaks: [(block: Int, character: Int)] = []
    /// The document's language and region, which numbers and dates in tables are written for.
    private let locale: Locale
    /// Formatters for dates in tables, by the pattern they show.
    private var dateFormatters: [String: DateFormatter] = [:]
    /// Where the body's content came from, for saving edits back.
    public private(set) var body = PagesBody()
    /// Whether the document is a page layout one, read from what is placed on its pages.
    public private(set) var isPageLayout = false
    /// Whether what is read is the body's own text, not text set in its tables or notes.
    private var recording: Bool { readingBody && storageDepth == 1 }

    public init(archive: IWorkArchive) {
        self.archive = archive
        let identifier = archive.objects(ofType: PagesReader.Types.documentSettings).first?.object.message.string(23)
        locale = Locale(identifier: identifier.flatMap { $0.isEmpty ? nil : $0 } ?? "en_US")
    }

    public mutating func convert(_ root: ProtoMessage) -> WordDocument {
        readPageSetup(root)
        let storage = archive[root.reference(4)].flatMap { $0.type == PagesReader.Types.storage ? $0.message : nil }
        readingBody = true
        var blocks = storage.map { self.blocks(from: $0) } ?? []
        readingBody = false
        var placedTables = [Int: [Table]]()
        let floating = archive[root.reference(3)]?.message.messages(1) ?? []
        if !floating.isEmpty {
            if blocks.allSatisfy(Self.isBlank) {
                // A page layout document has no body text, only a break between each page and the
                // next: its pages are what is placed on them.
                let count = sectionBreaks.count + Self.pageStarts(in: blocks).count
                sectionBreaks = []
                isPageLayout = true
                blocks = pageLayoutBlocks(floating, count: count)
            } else {
                // Objects placed on a page of a word-processing document stay on their page, so the
                // body's first paragraph holds them, each fixed to its page.
                var objects: [InlineImage] = []
                for page in floating {
                    let index = Int(clamping: page.uint(1))
                    for entry in page.messages(4) {
                        objects += floatingObjects(entry.reference(1), page: index, tables: &placedTables[index, default: []])
                    }
                }
                if !objects.isEmpty {
                    let first = blocks.firstIndex { if case .paragraph = $0 { true } else { false } }
                    if let first, case .paragraph(var paragraph) = blocks[first] {
                        paragraph.inlines.insert(contentsOf: objects.map { Inline(.image($0)) }, at: 0)
                        blocks[first] = .paragraph(paragraph)
                    } else {
                        let paragraph = Paragraph(inlines: objects.map { Inline(.image($0)) })
                        body.additions.insert(paragraph.id)
                        blocks.insert(.paragraph(paragraph), at: 0)
                    }
                }
            }
        }
        // A table cannot end the document; Word wants a paragraph after it.
        if blocks.isEmpty || { if case .table = blocks.last { true } else { false } }() {
            let paragraph = Paragraph()
            body.additions.insert(paragraph.id)
            blocks.append(.paragraph(paragraph))
        }
        document.body = blocks
        adoptStyles()
        if let storage { readSections(storage) }
        if !placedTables.isEmpty { insertPlacedTables(placedTables) }
        return document
    }

    static func layoutPages<Group>(_ groups: [Group], count: Int, number: (Group) -> Int?) -> [[Group]] {
        var pages = [[Group]](repeating: [], count: count)
        for (ordinal, group) in groups.enumerated() {
            let index = number(group) ?? ordinal
            // A corrupt page number must not allocate an unbounded run of blank sheets.
            let target = index >= 0 && index < max(10_000, count) ? index : ordinal
            if target >= pages.count { pages += repeatElement([], count: target - pages.count + 1) }
            pages[target].append(group)
        }
        return pages
    }

    static func pageStarts(in blocks: [Block]) -> [Int] {
        var starts = [0]
        for (index, block) in blocks.enumerated() {
            guard case .paragraph(let paragraph) = block else { continue }
            if paragraph.properties.pageBreakBefore == true && starts.last != index { starts.append(index) }
            for inline in paragraph.inlines where inline.content == .pageBreak { starts.append(index + 1) }
        }
        return starts
    }

    static func placeTable(_ placed: inout Table, atX left: Double, y top: Double, margin: Int, rotation: Double = 0) {
        guard left.isFinite, top.isFinite, abs(left) < 1_000_000, abs(top) < 1_000_000 else { return }
        let x = Int(rounding: left * 20), y = Int(rounding: top * 20)
        let angle = rotation.truncatingRemainder(dividingBy: 360)
        let extra = angle == 0 ? "" : """
             xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" xmlns:lib="urn:atelier:libretto:drawing" mc:Ignorable="lib" lib:tableRotation="\(angle)"
            """
        let position = "<w:tblpPr\(extra) w:horzAnchor=\"page\" w:vertAnchor=\"page\" w:tblpX=\"\(x)\" w:tblpY=\"\(y)\"/>"
        placed.preservedPropertiesXML = BodyWriter.defaultTableProperties.replacingOccurrences(
            of: "<w:tblW w:w=\"5000\" w:type=\"pct\"/>", with: position + "<w:tblW w:w=\"0\" w:type=\"auto\"/>"
        )
        placed.position = Table.Position(horizontal: "page", vertical: "page", x: Double(x) / 20, y: Double(y) / 20, rotation: angle)
        if x > margin { placed.indent = x - margin }
    }

    private mutating func placedTable(_ object: IWorkArchive.Object, parents: [ProtoMessage]) -> Table? {
        guard var placed = table(object.message) else {
            document.unsupportedFeatures.insert(.shapes)
            return nil
        }
        let geometry = Self.drawable(of: object)?.message(1)
        if let origin = geometry?.message(1) {
            let size = geometry?.message(2)
            var frame = InlineImage(relationshipID: "", width: size?.float(1) ?? 0, height: size?.float(2) ?? 0,
                                    horizontalOffset: origin.float(1) ?? 0, verticalOffset: origin.float(2) ?? 0)
            frame.rotation = Self.rotation(geometry)
            for parent in parents.reversed() { Self.place(&frame, in: parent) }
            Self.placeTable(&placed, atX: frame.horizontalOffset, y: frame.verticalOffset,
                            margin: document.pageSetup.marginLeft, rotation: frame.rotation)
        }
        return placed
    }

    private mutating func insertPlacedTables(_ tables: [Int: [Table]]) {
        let starts = Self.pageStarts(in: document.body)
        for (page, entries) in tables.sorted(by: { $0.key > $1.key }) where !entries.isEmpty {
            let target = min(starts[min(page, starts.count - 1)], max(0, document.body.count - 1))
            document.body.insert(contentsOf: entries.map(Block.table), at: target)
        }
    }

    /// What is placed on the pages, page by page: a paragraph for each page
    /// holding its objects, each where Pages places it on that page, with
    /// the page's background behind them, its tables after it, and a page
    /// break between pages.
    private mutating func pageLayoutBlocks(_ pages: [ProtoMessage], count: Int) -> [Block] {
        var blocks: [Block] = []
        let background = archive.objects(ofType: PagesReader.Types.section).first?.object.message.message(30)
            .flatMap { Self.fillHex($0) }
        let layout = Self.layoutPages(pages, count: count) { $0.optionalUInt(1).map { Int(clamping: $0) } }
        for (index, groups) in layout.enumerated() {
            if index > 0 {
                if case .paragraph(var last) = blocks.last {
                    last.inlines.append(Inline(.pageBreak))
                    blocks[blocks.count - 1] = .paragraph(last)
                } else {
                    blocks.append(.paragraph(Paragraph(inlines: [Inline(.pageBreak)])))
                }
            }
            var objects: [InlineImage] = []
            if let background {
                let size = pageSize
                objects.append(InlineImage(
                    relationshipID: "", width: size.width, height: size.height, isFloating: true, wrap: .behindText,
                    isHorizontalFromPage: true, verticalAnchor: .page, wrapDistances: WrapDistances(left: 0, right: 0),
                    object: .shape(ShapeSpec(geometry: "rect", fillHex: background, lineHex: nil, lineWidth: 0)), page: index
                ))
            }
            var tables: [Table] = []
            // Read in the order Pages stacks them, back to front.
            for entry in groups.flatMap({ $0.messages(4) }) {
                // Nothing on the page has text around it to wrap.
                objects += floatingObjects(entry.reference(1), page: index, tables: &tables).map {
                    var object = $0
                    object.wrap = .inFrontOfText
                    return object
                }
            }
            blocks.append(.paragraph(Paragraph(inlines: objects.map { Inline(.image($0)) })))
            blocks += tables.map { .table($0) }
        }
        return blocks
    }

    /// The page's size, in points.
    private var pageSize: (width: Double, height: Double) {
        (Double(document.pageSetup.width) / 20, Double(document.pageSetup.height) / 20)
    }

    // MARK: Drawables

    /// A drawable placed on a page, as floating objects fixed to the page,
    /// where it sits on it and wrapped as Pages wraps it: a picture, or a
    /// shape or text box drawn with its text. What Libretto cannot draw,
    /// such as charts, is noted as left out.
    private mutating func floatingObjects(_ identifier: UInt64?, page: Int, tables: inout [Table], parents: [ProtoMessage] = []) -> [InlineImage] {
        guard let identifier, let object = archive[identifier] else { return [] }
        guard activeDrawables.count < 64, activeDrawables.insert(identifier).inserted else {
            document.unsupportedFeatures.insert(.shapes)
            return []
        }
        defer { activeDrawables.remove(identifier) }
        var placed: InlineImage
        switch object.type {
        case PagesReader.Types.shapeInfo:
            guard let shape = shape(object.message) else { return [] }
            placed = shape
            if let id = object.message.reference(2), let storage = archive[id], case .shape(let spec) = shape.object,
               PagesTextBoxes.supports(storage.message, shape: spec) {
                placed.pagesTextStorage = id
            }
        case PagesReader.Types.image:
            guard let image = image(object.message) else {
                document.unsupportedFeatures.insert(.shapes)
                return []
            }
            placed = image
            if activeDrawables.count == 1 { body.pictureObjects[image.relationshipID] = identifier }
        case PagesReader.Types.chart:
            guard let graph = chart(object.message) else {
                document.unsupportedFeatures.insert(.shapes)
                return []
            }
            placed = graph
        case PagesReader.Types.tableInfo:
            if let table = placedTable(object, parents: parents) { tables.append(table) }
            return []
        case PagesReader.Types.group:
            return groupObjects(object.message, page: page, tables: &tables, parents: parents)
        default:
            document.unsupportedFeatures.insert(.shapes)
            return []
        }
        let drawable = Self.drawable(of: object)
        let geometry = drawable?.message(1)
        placed.isFloating = true
        placed.isHorizontalFromPage = true
        placed.verticalAnchor = .page
        placed.horizontalOffset += geometry?.message(1)?.float(1) ?? 0
        placed.verticalOffset += geometry?.message(1)?.float(2) ?? 0
        placed.page = page
        (placed.wrap, placed.wrapSide, placed.wrapDistances) = Self.wrap(drawable?.message(3))
        return [placed]
    }

    /// What a `TSD.GroupArchive` holds, each placed from the group's corner, the group
    /// where it sits on the page, and wrapped as the group is.
    private mutating func groupObjects(_ message: ProtoMessage, page: Int, tables: inout [Table], parents: [ProtoMessage]) -> [InlineImage] {
        let drawable = message.message(1)
        let geometry = drawable?.message(1)
        let wrap = Self.wrap(drawable?.message(3))
        let ancestors = geometry.map { parents + [$0] } ?? parents
        return message.messages(2).flatMap {
            floatingObjects($0.optionalUInt(1), page: page, tables: &tables, parents: ancestors)
        }.map { child in
            var placed = child
            Self.place(&placed, in: geometry)
            (placed.wrap, placed.wrapSide, placed.wrapDistances) = wrap
            return placed
        }
    }

    static func rotation(_ geometry: ProtoMessage?) -> Double {
        guard let degrees = geometry?.float(4), degrees.isFinite else { return 0 }
        return (-degrees).truncatingRemainder(dividingBy: 360)
    }

    static func place(_ child: inout InlineImage, in geometry: ProtoMessage?) {
        let corner = geometry?.message(1)
        let originX = child.horizontalOffset
        let originY = child.verticalOffset
        child.horizontalOffset += corner?.float(1) ?? 0
        child.verticalOffset += corner?.float(2) ?? 0
        let angle = rotation(geometry)
        guard angle != 0, let size = geometry?.message(2),
              let width = size.float(1), let height = size.float(2), width.isFinite, height.isFinite else { return }
        let radians = angle * .pi / 180
        let x = originX + (child.width - width) / 2
        let y = originY + (child.height - height) / 2
        child.horizontalOffset += x * (cos(radians) - 1) - y * sin(radians)
        child.verticalOffset += x * sin(radians) + y * (cos(radians) - 1)
        if case .shape(var shape) = child.object {
            shape.rotation += angle
            child.object = .shape(shape)
        } else {
            child.rotation += angle
        }
    }

    /// How text goes around a drawable, from its `TSD.ExteriorTextWrapArchive`:
    /// above and below it, or not at all; Automatic, down the side with more
    /// room; any other wrap, Around, down both. Text keeps the wrap's margin
    /// from it on every side.
    private static func wrap(_ wrap: ProtoMessage?) -> (ImageWrap, WrapSide, WrapDistances) {
        self.wrap(type: wrap?.uint(1) ?? 4, margin: wrap?.float(4) ?? 12)
    }

    /// A wrap by its type, as Pages and Pages '09 number them, and its margin.
    static func wrap(type: UInt64, margin: Double) -> (ImageWrap, WrapSide, WrapDistances) {
        let margin = max(0, margin)
        let distances = WrapDistances(top: margin, bottom: margin, left: margin, right: margin)
        switch type {
        case 3: return (.topAndBottom, .both, distances)
        case 4: return (.square, .largest, distances)
        case 5: return (.inFrontOfText, .both, distances)
        default: return (.square, .both, distances)
        }
    }

    /// A picture shown through a mask, cut to where the mask and the picture meet.
    private func mask(_ image: inout InlineImage, by message: ProtoMessage) {
        guard let mask = archive[message.reference(5)], mask.type == PagesReader.Types.mask,
              let geometry = mask.message.message(1)?.message(1), let size = geometry.message(2),
              image.width > 0, image.height > 0 else { return }
        let x = geometry.message(1)?.float(1) ?? 0
        let y = geometry.message(1)?.float(2) ?? 0
        let left = max(0, x), top = max(0, y)
        let right = min(image.width, x + (size.float(1) ?? image.width))
        let bottom = min(image.height, y + (size.float(2) ?? image.height))
        guard right > left, bottom > top else { return }
        let (preset, outline) = Self.outline(mask.message.message(2))
        if preset != "rect" || outline != nil {
            var style = ShapeSpec(geometry: preset, fillHex: nil, lineHex: nil, lineWidth: 0)
            style.outline = outline
            style.rotation = image.rotation
            image.pictureStyle = style
        }
        image.crop = ImageCrop(
            left: left / image.width, top: top / image.height,
            right: (image.width - right) / image.width, bottom: (image.height - bottom) / image.height
        )
        image.horizontalOffset += left
        image.verticalOffset += top
        image.width = right - left
        image.height = bottom - top
    }

    /// A `TSWP.ShapeInfoArchive`, a shape or text box, at its size: its
    /// outline, fill and line, and its text in its own formatting. `nil`
    /// for one that shows nothing.
    private mutating func shape(_ message: ProtoMessage) -> InlineImage? {
        let shapeArchive = message.message(1)
        let size = shapeArchive?.message(1)?.message(1)?.message(2)
        let width = size?.float(1) ?? 0
        let height = size?.float(2) ?? 0
        guard width > 0 || height > 0 else { return nil }
        var spec = ShapeSpec(fillHex: nil, lineHex: nil, lineWidth: 0, isTextBox: message.bool(6) == true)
        spec.rotation = Self.rotation(shapeArchive?.message(1)?.message(1))
        (spec.fillHex, spec.lineHex, spec.lineWidth) = shapeLook(shapeArchive?.reference(2))
        // Text of no colour of its own is black, as Pages draws it, on a fill; on the page, the page's ink.
        if spec.fillHex != nil { spec.textColorHex = "000000" }
        (spec.geometry, spec.outline) = Self.outline(shapeArchive?.message(3))
        if let storage = archive[message.reference(2)], storage.type == PagesReader.Types.storage {
            // Text set in a shape is not the body's, nor are its styles.
            storageDepth += 1
            let content = blocks(from: storage.message)
            storageDepth -= 1
            let paragraphs = Self.shapeParagraphs(content)
            if !paragraphs.allSatisfy({ $0.text.isEmpty }) {
                spec.paragraphs = paragraphs
                spec.text = paragraphs.map(\.text).joined(separator: "\n")
                spec.originalText = spec.text
            }
        }
        guard spec.fillHex != nil || spec.lineHex != nil || !spec.text.isEmpty else { return nil }
        return InlineImage(relationshipID: "", width: max(width, 1), height: max(height, 1), object: .shape(spec))
    }

    /// Paragraphs as a shape draws them: their text, in their runs' formatting. With `styles`, the
    /// formatting their styles give them too, theme fonts named, and a paragraph that says nothing
    /// of its alignment set from the leading edge, as a Word text box sets it.
    static func shapeParagraphs(_ blocks: [Block], styles: StyleSheet? = nil) -> [ShapeParagraph] {
        blocks.flatMap(\.paragraphs).map { paragraph in
            var runs: [ShapeRun] = []
            let properties = styles?.resolvedParagraphProperties(paragraph.properties) ?? paragraph.properties
            func look(_ style: RunStyle) -> RunStyle {
                guard let styles else { return style }
                var resolved = styles.resolvedRunStyle(style, paragraphStyleID: paragraph.properties.styleID)
                switch resolved.fontName {
                case RunStyle.minorThemeFont?: resolved.fontName = styles.minorFont
                case RunStyle.majorThemeFont?: resolved.fontName = styles.majorFont
                default: break
                }
                return resolved
            }
            for inline in paragraph.inlines {
                let text: String
                switch inline.content {
                case .text(let string): text = string
                case .tab: text = "\t"
                case .lineBreak: text = "\u{2028}"
                case .runChild(_, let display?), .paragraphChild(_, let display?): text = display
                default: continue
                }
                let style = look(inline.format.style)
                if let last = runs.last, last.style == style {
                    runs[runs.count - 1].text += text
                } else {
                    runs.append(ShapeRun(text: text, style: style))
                }
            }
            var multiple: Double?
            if let spacing = properties.lineSpacing, spacing.rule == .auto, spacing.line != 240 {
                multiple = Double(spacing.line) / 240
            }
            return ShapeParagraph(
                runs: runs, alignment: properties.alignment ?? (styles == nil ? nil : .leading), spaceBefore: Double(properties.spacingBefore ?? 0) / 20,
                spaceAfter: Double(properties.spacingAfter ?? 0) / 20, lineHeightMultiple: multiple
            )
        }
    }

    /// A shape style's fill and line, and how wide the line is, from the
    /// style or the first it inherits from that says.
    private func shapeLook(_ styleID: UInt64?) -> (fill: String?, line: String?, lineWidth: Double) {
        var chain: [ProtoMessage] = []
        var next = styleID
        while let current = next, let style = archive[current]?.message, chain.count < 32 {
            if let properties = style.message(1)?.message(11) { chain.append(properties) }
            next = style.message(1)?.message(1)?.reference(3)
        }
        let fill = chain.first { $0.has(1) }?.message(1).flatMap { Self.fillHex($0) }
        guard let stroke = chain.first(where: { $0.has(2) })?.message(2),
              stroke.message(6)?.uint(1) != 2, let color = stroke.message(1), color.float(6) != 0,
              let line = Self.hex(color) else { return (fill, nil, 0) }
        return (fill, line, stroke.float(2) ?? 1)
    }

    /// A `TSD.FillArchive`'s colour: its own, or a gradient's first; `nil` for none or a picture.
    static func fillHex(_ fill: ProtoMessage) -> String? {
        let color = fill.message(1) ?? fill.message(2)?.messages(2).first?.message(1)
        guard let color, color.float(6) != 0 else { return nil }
        return hex(color)
    }

    /// A `TSD.PathSourceArchive`'s outline: a preset Word has, or a path of its own.
    private static func outline(_ source: ProtoMessage?) -> (String, ShapeOutline?) {
        guard let source else { return ("rect", nil) }
        let flipsAcross = source.bool(1) == true
        let flipsDown = source.bool(2) == true
        func point(_ message: ProtoMessage?) -> ShapePoint {
            ShapePoint(x: message?.float(1) ?? 0, y: message?.float(2) ?? 0)
        }
        if let bezier = source.message(5), let path = bezier.message(3) {
            let size = bezier.message(2)
            var width = size?.float(1) ?? 0
            var height = size?.float(2) ?? 0
            var elements: [ShapeOutline.Element] = []
            var points: [ShapePoint] = []
            for element in path.messages(1) {
                let at = element.messages(2).map { point($0) }
                points += at
                switch (element.uint(1), at.count) {
                case (1, 1...): elements.append(.move(at[0]))
                case (2, 1...): elements.append(.line(at[0]))
                case (3, 2...): elements.append(.quadCurve(at[1], control: at[0]))
                case (4, 3...): elements.append(.curve(at[2], control1: at[0], control2: at[1]))
                case (5, _): elements.append(.close)
                default: break
                }
            }
            if width <= 0 { width = points.map(\.x).max() ?? 0 }
            if height <= 0 { height = points.map(\.y).max() ?? 0 }
            guard width > 0 || height > 0 else { return ("rect", nil) }
            func flipped(_ point: ShapePoint) -> ShapePoint {
                ShapePoint(x: flipsAcross ? width - point.x : point.x, y: flipsDown ? height - point.y : point.y)
            }
            if flipsAcross || flipsDown {
                elements = elements.map { element in
                    switch element {
                    case .move(let to): .move(flipped(to))
                    case .line(let to): .line(flipped(to))
                    case .quadCurve(let to, let control): .quadCurve(flipped(to), control: flipped(control))
                    case .curve(let to, let c1, let c2): .curve(flipped(to), control1: flipped(c1), control2: flipped(c2))
                    case .close: .close
                    }
                }
            }
            return ("rect", ShapeOutline(width: max(width, 1), height: max(height, 1), elements: elements))
        }
        if let scalar = source.message(4) {
            let size = scalar.message(3)
            return scalarOutline(
                type: scalar.uint(1), amount: scalar.float(2) ?? 0,
                width: max(size?.float(1) ?? 100, 1), height: max(size?.float(2) ?? 100, 1)
            )
        }
        if let pointSource = source.message(3) {
            switch pointSource.uint(1) {
            case 0: return (flipsAcross ? "rightArrow" : "leftArrow", nil)
            case 1, 10: return (flipsAcross ? "leftArrow" : "rightArrow", nil)
            case 100: return ("star5", nil)
            case 200: return ("plus", nil)
            default: return ("rect", nil)
            }
        }
        return ("rect", nil)
    }

    /// The outline a scalar path draws: a rectangle with its corners
    /// rounded by the scalar, or a regular polygon with that many sides.
    static func scalarOutline(type: UInt64, amount: Double, width: Double, height: Double) -> (String, ShapeOutline?) {
        switch type {
        case 0:
            let r = min(max(0, amount), width / 2, height / 2)
            guard r > 0 else { return ("rect", nil) }
            let p = { (x: Double, y: Double) in ShapePoint(x: x, y: y) }
            return ("roundRect", ShapeOutline(width: width, height: height, elements: [
                .move(p(r, 0)), .line(p(width - r, 0)), .quadCurve(p(width, r), control: p(width, 0)),
                .line(p(width, height - r)), .quadCurve(p(width - r, height), control: p(width, height)),
                .line(p(r, height)), .quadCurve(p(0, height - r), control: p(0, height)),
                .line(p(0, r)), .quadCurve(p(r, 0), control: p(0, 0)), .close,
            ]))
        case 1:
            guard amount.isFinite else { return ("rect", nil) }
            let sides = Int(min(max(3, amount.rounded()), 64))
            let points = (0..<sides).map { index -> ShapePoint in
                let angle = Double(index) * 2 * .pi / Double(sides) - .pi / 2
                return ShapePoint(x: width / 2 + cos(angle) * width / 2, y: height / 2 + sin(angle) * height / 2)
            }
            return ("rect", ShapeOutline(
                width: width, height: height, elements: [.move(points[0])] + points.dropFirst().map { .line($0) } + [.close]
            ))
        default:
            return ("rect", nil)
        }
    }

    /// A drawable's `TSD.DrawableArchive`, from a picture, or from the shape that one is the super of.
    private static func drawable(of object: IWorkArchive.Object) -> ProtoMessage? {
        object.type == PagesReader.Types.shapeInfo ? object.message.message(1)?.message(1) : object.message.message(1)
    }

    /// Whether a block shows nothing: a paragraph with no text, or only breaks.
    private static func isBlank(_ block: Block) -> Bool {
        guard case .paragraph(let paragraph) = block else { return false }
        return paragraph.inlines.allSatisfy { $0.content == .pageBreak }
    }

    private mutating func readPageSetup(_ root: ProtoMessage) {
        func twips(_ field: Int) -> Int? {
            root.float(field).map { Int(rounding: $0 * 20) }
        }
        var setup = document.pageSetup
        if let width = twips(30), let height = twips(31), width > 0, height > 0 {
            setup.width = width
            setup.height = height
        }
        setup.marginLeft = twips(32) ?? setup.marginLeft
        setup.marginRight = twips(33) ?? setup.marginRight
        setup.marginTop = twips(34) ?? setup.marginTop
        setup.marginBottom = twips(35) ?? setup.marginBottom
        setup.headerDistance = twips(36) ?? setup.headerDistance
        setup.footerDistance = twips(37) ?? setup.footerDistance
        document.pageSetup = setup
    }

    private mutating func adoptStyles() {
        document.adoptPagesStyles(body: bodyStyles.mostUsed, headings: headingStyles)
    }

    // MARK: Text

    /// The blocks a text storage holds: its paragraphs, and the tables set in them.
    public mutating func blocks(from storage: ProtoMessage) -> [Block] {
        storageDepth += 1
        defer { storageDepth -= 1 }
        let text = Array(storage.strings(3).joined().utf16)
        let paragraphStyles = AttributeTable(storage.message(5))
        // Each paragraph's list level, and the number its list starts over at, if it does.
        let paragraphData = storage.message(6)?.messages(1).map {
            (index: Int(clamping: $0.uint(1)), level: Int(clamping: $0.uint(2)), start: Int(clamping: $0.uint(3)))
        } ?? []
        let listStyles = AttributeTable(storage.message(7))
        let characterStyles = AttributeTable(storage.message(8))
        let attachments = AttributeTable(storage.message(9))
        let footnotes = AttributeTable(storage.message(16))
        let smartFields = AttributeTable(storage.message(11))
        let bookmarks = recording ? bookmarkMarkers(storage.message(15), text: text) : [:]
        // Text Pages has tracked as inserted or deleted, and ranges that are commented on.
        let insertions = AttributeTable(storage.message(21))
        let deletions = AttributeTable(storage.message(22))
        let highlights = AttributeTable(storage.message(23))
        var openComment: (highlight: UInt64, id: String)?

        var blocks: [Block] = []
        var start = 0
        // The paragraph data in effect, which moves on with the paragraphs.
        var dataIndex = -1
        while start <= text.count {
            var end = start
            while end < text.count, !Self.paragraphTerminators.contains(text[end]) { end += 1 }

            let styleID = paragraphStyles.inheritedObject(at: start)
            var paragraphFormat = PagesParagraphProperties()
            var baseCharacters = PagesCharacterProperties()
            if let styleID { (paragraphFormat, baseCharacters) = paragraphStyle(styleID) }
            var paragraph = Paragraph(properties: paragraphProperties(of: styleID))
            // The blocks after the first the paragraph becomes carry it on, rather than start one of their own.
            let firstBlock = blocks.count
            let listStyleID = listStyles.inheritedObject(at: start)
            var listNumberingID = listStyleID.flatMap { list(for: $0) }
            if storageDepth == 1 {
                if let level = paragraphFormat.outlineLevel ?? nil {
                    if headingStyles[level] == nil { headingStyles[level] = (paragraphFormat, baseCharacters) }
                } else if listNumberingID == nil, start < end {
                    bodyStyles.add(styleID, (paragraphFormat, baseCharacters))
                }
            }
            while dataIndex + 1 < paragraphData.count, paragraphData[dataIndex + 1].index <= start { dataIndex += 1 }
            let data = paragraphData.indices.contains(dataIndex) ? paragraphData[dataIndex] : nil
            if let listStyleID, let numberingID = listNumberingID {
                listNumberingID = numbering(of: listStyleID, list: numberingID, level: min(data?.level ?? 0, 8),
                                            startingOverAt: data?.index == start ? data?.start ?? 0 : 0)
            }
            if let numberingID = listNumberingID {
                let level = data?.level ?? 0
                paragraph.properties.list = ListReference(numberingID: numberingID, level: min(level, 8))
                // The list's own indents apply, as they do in Pages.
                paragraph.properties.indentLeft = nil
                paragraph.properties.indentFirstLine = nil
            }

            // Whether a table set in the paragraph split it.
            var splitByTable = false
            var pending: [UInt16] = []
            var pendingFormat = RunFormat()
            var pendingLink: Hyperlink?
            var pendingRevision: Revision?
            func flush() {
                guard !pending.isEmpty else { return }
                paragraph.inlines.append(Inline(
                    .text(String(decoding: pending, as: UTF16.self)), format: pendingFormat, hyperlink: pendingLink,
                    revision: pendingRevision
                ))
                pending = []
            }
            for index in start...min(end, text.count) {
                if let markers = bookmarks[index] {
                    flush()
                    paragraph.inlines += markers
                }
                // A comment's range ends before the first character it leaves out, and starts at its first.
                let highlight = index < text.count ? highlights.object(at: index) : nil
                if highlight != openComment?.highlight, index < end || highlight == nil {
                    flush()
                    if let open = openComment {
                        for reply in (replies[open.id] ?? []).reversed() {
                            paragraph.inlines += CommentAnchors.end(reply, referenceStyleID: nil)
                        }
                        paragraph.inlines += CommentAnchors.end(open.id, referenceStyleID: nil)
                        openComment = nil
                    }
                    if index < end, let highlight, let id = comment(highlight) {
                        paragraph.inlines.append(CommentAnchors.start(id))
                        for reply in replies[id] ?? [] { paragraph.inlines.append(CommentAnchors.start(reply)) }
                        openComment = (highlight, id)
                    }
                }
                let revision = (deletions.object(at: index) ?? insertions.object(at: index)).flatMap { change in
                    trackedChange(change, kind: deletions.object(at: index) != nil ? .deletion : .insertion)
                }
                guard index < end else {
                    // A paragraph mark Pages tracks as deleted joins its paragraph to the next once the change is accepted.
                    if index < text.count, let revision { paragraph.markRevision = revision }
                    break
                }
                let unit = text[index]
                let format = runFormat(paragraphStyle: styleID, characterStyle: characterStyles.object(at: index))
                let link = smartFields.object(at: index).flatMap { hyperlink($0) }
                if format != pendingFormat || link != pendingLink || revision != pendingRevision {
                    flush()
                    pendingFormat = format
                    pendingLink = link
                    pendingRevision = revision
                }
                switch unit {
                case 0x09:
                    flush()
                    paragraph.inlines.append(Inline(.tab, format: format, hyperlink: link, revision: revision))
                case 0x2028:
                    flush()
                    paragraph.inlines.append(Inline(.lineBreak, format: format, hyperlink: link, revision: revision))
                case 0x000E:
                    flush()
                    if let reference = footnote(footnotes.object(at: index)) {
                        if recording, let attachment = footnotes.object(at: index) { body.notes[reference.id] = attachment }
                        var noteFormat = format
                        noteFormat.style.verticalAlignment = .superscript
                        paragraph.inlines.append(Inline(.note(reference), format: noteFormat, revision: revision))
                    }
                case 0xFFFC:
                    flush()
                    let attachmentID = attachments.object(at: index)
                    switch attachment(attachmentID) {
                    case .image(let image):
                        // A shape is kept where it is in the Pages text, as it is not written back.
                        if recording, let attachmentID, image.object == nil {
                            body.images[image.relationshipID] = attachmentID
                            body.pictureObjects[image.relationshipID] = archive[attachmentID]?.message.reference(1)
                        }
                        paragraph.inlines.append(Inline(.image(image), format: format, revision: revision))
                    case .table(let table):
                        if recording, let attachmentID { body.tables[table.id] = attachmentID }
                        // The text before a table set in a paragraph stays above it, and the rest goes below.
                        var rest = Paragraph(properties: paragraph.properties)
                        if !paragraph.inlines.isEmpty {
                            blocks.append(.paragraph(paragraph))
                            // The rest is the same list item, which is not numbered again.
                            rest.properties.list = nil
                        }
                        blocks.append(.table(table))
                        paragraph = rest
                        splitByTable = true
                    case .field(let code):
                        paragraph.inlines += Fields.inlines(code: code, result: "1", format: format).map {
                            var inline = $0
                            inline.revision = revision
                            return inline
                        }
                    case nil: break
                    }
                case 0x00..<0x20:
                    // Other markers, such as for comments and fields, take no room.
                    break
                default:
                    pending.append(unit)
                }
            }
            flush()
            // A section break in the body ends a section, which is given its page once the text is read.
            let endsSection = readingBody && storageDepth == 1 && end < text.count && text[end] == 0x04
            if end < text.count, text[end] == 0x05 || text[end] == 0x04, !endsSection {
                paragraph.inlines.append(Inline(.pageBreak))
            }
            // A paragraph that only held a table becomes the table.
            if !splitByTable || !paragraph.inlines.isEmpty || paragraph.markRevision != nil {
                blocks.append(.paragraph(paragraph))
            }
            if endsSection {
                // A section ends with a paragraph, which a table cannot be.
                if case .paragraph = blocks.last {} else { blocks.append(.paragraph(Paragraph())) }
                sectionBreaks.append((blocks.count - 1, end))
            }
            if recording, blocks.count > firstBlock + 1 {
                body.continuations.formUnion(blocks[(firstBlock + 1)...].map(\.id))
            }
            start = end + 1
        }
        return blocks
    }

    /// Paragraph breaks, and the page and section breaks that also end a paragraph.
    private static let paragraphTerminators: Set<UInt16> = [0x0A, 0x2029, 0x04, 0x05]

    /// The plain text of a storage, its paragraphs a line each, with page
    /// numbers as the placeholders headers and footers fill in.
    public func plainText(of storage: ProtoMessage) -> String {
        let text = Array(storage.strings(3).joined().utf16)
        let attachments = AttributeTable(storage.message(9))
        var result: [UInt16] = []
        for (index, unit) in text.enumerated() {
            switch unit {
            case 0x0A, 0x2029, 0x2028:
                result.append(0x0A)
            case 0x09:
                result.append(unit)
            case 0xFFFC:
                guard let field = archive[attachments.object(at: index)], field.type == PagesReader.Types.pageNumber
                else { continue }
                let placeholder = field.message.message(1)?.uint(2) == 1
                    ? HeaderFooterText.pageCountPlaceholder : HeaderFooterText.pageNumberPlaceholder
                result += placeholder.utf16
            case 0x00..<0x20:
                continue
            default:
                result.append(unit)
            }
        }
        return String(decoding: result, as: UTF16.self).trimmingCharacters(in: .newlines)
    }

    private mutating func bookmarkMarkers(_ table: ProtoMessage?, text: [UInt16]) -> [Int: [Inline]] {
        guard let table else { return [:] }
        let entries = table.messages(1)
        var markers: [Int: [Inline]] = [:]
        var ids = Set<UInt64>()
        var names = Set<String>()
        body.hasOpaqueBookmarks = true
        func boundary(_ index: Int) -> Bool {
            index <= text.count && (index == text.count || !(0xDC00...0xDFFF).contains(text[index]))
        }
        for (index, entry) in entries.enumerated() {
            guard let id = entry.reference(2) else { continue }
            let start = Int(clamping: entry.uint(1))
            let next = index + 1 < entries.count ? Int(clamping: entries[index + 1].uint(1)) : text.count
            guard let field = archive[id], field.type == PagesReader.Types.bookmark,
                  let name = field.message.string(2), !name.isEmpty, field.message.uint(4) == 0,
                  ids.insert(id).inserted, names.insert(name.lowercased()).inserted,
                  boundary(start), boundary(next), start <= next else { return [:] }
            let end = field.message.uint(3) == 0 ? start : next
            markers[start, default: []].append(BookmarkAnchors.start(id: String(id), name: name))
            markers[end, default: []].append(BookmarkAnchors.end(id: String(id)))
        }
        body.bookmarks = ids
        body.hasOpaqueBookmarks = false
        return markers
    }

    /// A link to the address a `TSWP.HyperlinkFieldArchive` holds, made the first time it is met.
    private mutating func hyperlink(_ identifier: UInt64) -> Hyperlink? {
        if let known = links[identifier] { return known }
        guard let field = archive[identifier], field.type == PagesReader.Types.hyperlink,
              let address = field.message.string(2), !address.isEmpty else {
            links[identifier] = .some(nil)
            return nil
        }
        let id = document.package.unusedRelationshipID()
        document.package.addedLinks[id] = address
        let link = Hyperlink(
            relationshipID: id, anchor: nil, url: URL(string: address),
            attributesXML: " r:id=\"\(id)\" w:history=\"1\""
        )
        links[identifier] = link
        body.links[id] = identifier
        return link
    }

    // MARK: Changes and comments

    /// A tracked change from a `TSWP.ChangeArchive`, by the author of its
    /// `TSWP.ChangeSessionArchive`, at its date, made the first time it is met.
    private mutating func trackedChange(_ identifier: UInt64, kind: Revision.Kind) -> Revision {
        if let known = revisions[identifier], known.kind == kind { return known }
        let change = archive[identifier]?.message
        let author = archive[change.flatMap { archive[$0.reference(3)]?.message.reference(1) }]?.message.string(1)
        let revision = Revision(
            kind: kind, author: author.flatMap { $0.isEmpty ? nil : $0 } ?? "Pages",
            date: change?.message(2)?.float(1).flatMap(Self.isoDate)
        )
        revisions[identifier] = revision
        return revision
    }

    /// The comment a `TSWP.HighlightArchive` holds, made the first time it is
    /// met, with its replies: its `TSD.CommentStorageArchive`'s text, author
    /// and date. `nil` for a highlight with no comment.
    private mutating func comment(_ identifier: UInt64) -> String? {
        if let known = comments[identifier] { return known }
        var id: String?
        if let record = archive[identifier]?.message.reference(1),
           let storage = archive[record]?.message, storage.has(1) {
            let comment = makeComment(storage, parentParaID: nil)
            id = comment.id
            body.commentRecords[comment.id] = record
            for child in storage.messages(4) {
                guard let key = child.optionalUInt(1), let reply = archive[key]?.message else { continue }
                let response = makeComment(reply, parentParaID: comment.paraID)
                body.commentRecords[response.id] = key
                replies[comment.id, default: []].append(response.id)
            }
        }
        comments[identifier] = .some(id)
        if let id { body.comments[identifier] = id }
        return id
    }

    private mutating func makeComment(_ storage: ProtoMessage, parentParaID: String?) -> Comment {
        let author = archive[storage.reference(3)]?.message.string(1) ?? ""
        let comment = Comment(
            id: document.unusedCommentID(), author: author,
            initials: author.isEmpty ? nil : author.split(separator: " ").compactMap(\.first).map(String.init).joined(),
            date: storage.message(2)?.float(1).flatMap(Self.isoDate), text: storage.string(1) ?? "",
            paraID: document.unusedCommentParaID(), parentParaID: parentParaID
        )
        document.comments.append(comment)
        return comment
    }

    /// A `TSP.Date`'s seconds since 2001 as ISO 8601, as Word dates changes and comments.
    private static func isoDate(_ seconds: Double) -> String? {
        guard seconds.isFinite, abs(seconds) < 1e11 else { return nil }
        return ISO8601DateFormatter().string(from: Date(timeIntervalSinceReferenceDate: seconds))
    }

    /// What a paragraph in a paragraph style reads as, before any list it is in.
    public mutating func paragraphProperties(of styleID: UInt64?) -> ParagraphProperties {
        guard let styleID else { return ParagraphProperties() }
        let (format, characters) = paragraphStyle(styleID)
        var properties = format.paragraphProperties
        properties.lineSpacing = format.lineSpacing(fontSize: characters.fontSize)
        return properties
    }

    /// The format of text in a paragraph style and a character style.
    public mutating func runFormat(paragraphStyle styleID: UInt64?, characterStyle characterStyleID: UInt64?) -> RunFormat {
        if let known = runFormats[[styleID, characterStyleID]] { return known }
        let base = styleID.map { paragraphStyle($0).1 } ?? PagesCharacterProperties()
        let characters = characterStyleID.map { characterStyle($0) } ?? PagesCharacterProperties()
        let format = RunFormat(style: base.overlaid(with: characters).runStyle)
        runFormats[[styleID, characterStyleID]] = format
        return format
    }

    public mutating func paragraphStyle(_ identifier: UInt64) -> (PagesParagraphProperties, PagesCharacterProperties) {
        if let cached = paragraphStyles[identifier] { return cached }
        var chain: [ProtoMessage] = []
        var next: UInt64? = identifier
        while let current = next, let object = archive[current], object.type == PagesReader.Types.paragraphStyle,
              chain.count < 32 {
            chain.append(object.message)
            next = object.message.message(1)?.reference(3)
        }
        var paragraph = PagesParagraphProperties()
        var characters = PagesCharacterProperties()
        for style in chain.reversed() {
            if let properties = style.message(12) { paragraph = paragraph.overlaid(with: PagesParagraphProperties(properties)) }
            if let properties = style.message(11) { characters = characters.overlaid(with: PagesCharacterProperties(properties)) }
        }
        paragraphStyles[identifier] = (paragraph, characters)
        return (paragraph, characters)
    }

    public mutating func characterStyle(_ identifier: UInt64) -> PagesCharacterProperties {
        if let cached = characterStyles[identifier] { return cached }
        var chain: [ProtoMessage] = []
        var next: UInt64? = identifier
        while let current = next, let object = archive[current], object.type == PagesReader.Types.characterStyle,
              chain.count < 32 {
            chain.append(object.message)
            next = object.message.message(1)?.reference(3)
        }
        let properties = chain.reversed().reduce(PagesCharacterProperties()) { result, style in
            style.message(11).map { result.overlaid(with: PagesCharacterProperties($0)) } ?? result
        }
        characterStyles[identifier] = properties
        return properties
    }

    // MARK: Lists

    /// The list a `TSWP.ListStyleArchive` becomes, made the first time it is
    /// met; `nil` if it labels nothing.
    private mutating func list(for identifier: UInt64) -> Int? {
        if let known = lists[identifier] { return known }
        guard let style = archive[identifier], style.type == PagesReader.Types.listStyle else { return nil }
        let labelTypes = style.message.uints(11)
        let numberTypes = style.message.uints(15)
        let bullets = style.message.strings(16)
        func value<T>(_ values: [T], _ level: Int) -> T? {
            values.isEmpty ? nil : values[min(level, values.count - 1)]
        }
        guard let first = labelTypes.first, first != 0 else {
            lists[identifier] = .some(nil)
            return nil
        }
        let standardBullets = ["\u{2022}", "\u{25E6}", "\u{25AA}"]
        let levels = Dictionary(uniqueKeysWithValues: (0..<9).map { level -> (Int, NumberingDefinitions.ListLevel) in
            let indent = 720 * (level + 1)
            if value(labelTypes, level) == 3 {
                let (format, pattern) = Self.numberFormat(value(numberTypes, level) ?? 0)
                return (level, NumberingDefinitions.ListLevel(
                    format: format, text: pattern.replacingOccurrences(of: "%", with: "%\(level + 1)"),
                    indentLeft: indent, hanging: 360
                ))
            }
            let bullet = value(bullets, level).flatMap { $0.isEmpty ? nil : $0 } ?? standardBullets[level % 3]
            return (level, NumberingDefinitions.ListLevel(format: "bullet", text: bullet, indentLeft: indent, hanging: 360))
        })
        let numberingID = document.numbering.addList(levels: levels, kind: first == 3 ? .numbered : .bulleted)
        lists[identifier] = numberingID
        body.lists[numberingID] = identifier
        return numberingID
    }

    /// The list a paragraph in a list style is numbered in: the one the
    /// paragraphs before in the style are, or, where Pages starts the list
    /// over, a new one, which starts at the number Pages gives.
    private mutating func numbering(of listStyleID: UInt64, list: Int, level: Int, startingOverAt start: Int) -> Int {
        if start > 0, numberingInUse[listStyleID] != nil || start != 1 {
            numberingInUse[listStyleID] = document.numbering.restartList(list, level: level, at: start) ?? list
        } else if numberingInUse[listStyleID] == nil {
            numberingInUse[listStyleID] = list
        }
        let numberingID = numberingInUse[listStyleID] ?? list
        body.lists[numberingID] = listStyleID
        return numberingID
    }

    /// `w:numFmt` and `w:lvlText`, with `%` for the number, for a `TSWP.ListStyleArchive.NumberType`.
    private static func numberFormat(_ type: UInt64) -> (String, String) {
        let formats = ["decimal", "upperRoman", "lowerRoman", "upperLetter", "lowerLetter"]
        guard type < 15 else { return ("decimal", "%.") }
        let patterns = ["%.", "(%)", "%)"]
        return (formats[Int(type) / 3], patterns[Int(type) % 3])
    }

    // MARK: Attachments

    private enum Attachment {
        case image(InlineImage)
        case table(Table)
        /// A field, by its code, such as `PAGE`.
        case field(String)
    }

    private mutating func attachment(_ identifier: UInt64?) -> Attachment? {
        guard let attachment = archive[identifier] else { return nil }
        if attachment.type == PagesReader.Types.pageNumber {
            return .field(attachment.message.message(1)?.uint(2) == 1 ? "NUMPAGES" : "PAGE")
        }
        guard attachment.type == PagesReader.Types.drawableAttachment,
              let drawable = archive[attachment.message.reference(1)] else { return nil }
        switch drawable.type {
        case PagesReader.Types.image:
            if let image = image(drawable.message) { return .image(image) }
        case PagesReader.Types.chart:
            if let graph = chart(drawable.message) { return .image(graph) }
        case PagesReader.Types.tableInfo:
            if let table = table(drawable.message) { return .table(table) }
        case PagesReader.Types.shapeInfo:
            // A shape or text box set in the text, drawn in its line.
            if let shape = shape(drawable.message) { return .image(shape) }
            return nil
        default:
            break
        }
        document.unsupportedFeatures.insert(.shapes)
        return nil
    }

    mutating func chart(_ message: ProtoMessage) -> InlineImage? {
        guard let chart = message.message(10000), let grid = chart.message(7) else { return nil }
        let rows = grid.messages(3).map { $0.messages(1).map { $0.float(1) ?? $0.float(2) } }
        let width = rows.map(\.count).max() ?? 0
        guard width > 0, rows.count <= 100_000 / width else { return nil }
        let type = chart.uint(1)
        var byColumn = chart.uint(5) == 2
        if [5, 16, 25].contains(type), width == 1 || rows.count == 1 { byColumn = width == 1 }
        let names = grid.strings(byColumn ? 2 : 1)
        let labels = grid.strings(byColumn ? 1 : 2)
        let count = byColumn ? width : rows.count
        let length = byColumn ? rows.count : width
        let kind: String
        switch type {
        case 1, 2, 6, 7, 12, 13, 17, 18, 20, 21: kind = "barChart"
        case 3, 14: kind = "lineChart"
        case 4, 8, 15, 19: kind = "areaChart"
        case 5, 16: kind = "pieChart"
        case 9, 23: kind = "scatterChart"
        case 22, 24: kind = "bubbleChart"
        case 10, 11: kind = "barChart"
        case 25: kind = "doughnutChart"
        case 27: kind = "radarChart"
        default: return nil
        }
        let bars = [2, 7, 13, 18, 21].contains(type)
        let stacked = [6, 7, 8, 17, 18, 19].contains(type)
        let round = kind == "pieChart" || kind == "doughnutChart"
        let bubble = kind == "bubbleChart"
        let numeric = bubble || kind == "scatterChart"
        let options = archive[chart.reference(10)]?.message.message(10000)
        var xml = #"<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><c:chart>"#
        if options?.bool(21) == true, let title = options?.string(23), !title.isEmpty {
            xml += #"<c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>\#(XMLLite.escape(title))</a:t></a:r></a:p></c:rich></c:tx></c:title>"#
        }
        xml += "<c:plotArea>"
        var categories = ""
        if !numeric {
            categories = #"<c:cat><c:strLit><c:ptCount val="\#(length)"/>"#
            for j in 0..<length {
                let label = labels.indices.contains(j) ? labels[j] : String(j + 1)
                categories += #"<c:pt idx="\#(j)"><c:v>\#(XMLLite.escape(label))</c:v></c:pt>"#
            }
            categories += "</c:strLit></c:cat>"
            guard count <= 8_000_000 / categories.utf8.count else { return nil }
        }
        func values(_ tag: String, at i: Int) -> String {
            var result = #"<c:\#(tag)><c:numLit><c:formatCode>General</c:formatCode><c:ptCount val="\#(length)"/>"#
            for j in 0..<length {
                let row = rows[byColumn ? j : i], column = byColumn ? i : j
                if row.indices.contains(column), let value = row[column], value.isFinite {
                    result += #"<c:pt idx="\#(j)"><c:v>\#(value)</c:v></c:pt>"#
                }
            }
            return result + "</c:numLit></c:\(tag)>"
        }
        let separateX = numeric && chart.uint(2) == 1
        let step = (separateX ? 1 : 0) + (bubble ? 2 : 1)
        let seriesCount = (count - (numeric && !separateX ? 1 : 0)) / step
        guard seriesCount > 0 else { return nil }
        struct Group: Equatable {
            let kind: String
            let secondary: Bool
        }
        var groups = [Group](repeating: Group(kind: kind, secondary: false), count: seriesCount)
        if type == 10 || type == 11 {
            var styles: [Int: ProtoMessage] = [:]
            for entry in chart.message(19)?.messages(2) ?? [] {
                guard entry.uint(1) < UInt64(seriesCount) else { continue }
                styles[Int(entry.uint(1))] = archive[entry.reference(2)]?.message.message(10000)
            }
            for i in groups.indices {
                let style = styles[i]
                let seriesKind: String
                switch style?.uint(26) {
                case 0 where style?.has(26) == true: seriesKind = "barChart"
                case 1: seriesKind = "areaChart"
                case 2: seriesKind = "lineChart"
                default: seriesKind = i == 0 ? "barChart" : "lineChart"
                }
                let right = style?.has(64) == true ? style?.uint(64) == 1 : i > 0
                groups[i] = Group(kind: seriesKind, secondary: type == 11 && right)
            }
        }
        let dual = groups.contains { $0.secondary } && groups.contains { !$0.secondary }
        var order: [Group] = []
        for side in [false, true] {
            for group in groups where group.secondary == side && !order.contains(group) { order.append(group) }
        }
        for group in order {
            xml += "<c:\(group.kind)>"
            if group.kind == "barChart" { xml += #"<c:barDir val="\#(bars ? "bar" : "col")"/>"# }
            if kind == "scatterChart" {
                xml += #"<c:scatterStyle val="marker"/>"#
            } else if kind == "radarChart" {
                xml += #"<c:radarStyle val="marker"/>"#
            } else if round {
                xml += #"<c:varyColors val="1"/>"#
            } else if !numeric {
                let grouping = stacked ? "stacked" : (group.kind == "barChart" ? "clustered" : "standard")
                xml += #"<c:grouping val="\#(grouping)"/>"#
            }
            for i in groups.indices where groups[i] == group {
                let y = i * step + (numeric ? 1 : 0)
                let name = names.indices.contains(y) ? names[y] : String(i + 1)
                xml += #"<c:ser><c:idx val="\#(i)"/><c:order val="\#(i)"/><c:tx><c:v>\#(XMLLite.escape(name))</c:v></c:tx>"#
                if numeric {
                    xml += values("xVal", at: separateX ? y - 1 : 0)
                    xml += values("yVal", at: y)
                    if bubble { xml += values("bubbleSize", at: y + 1) }
                } else {
                    xml += categories + values("val", at: y)
                }
                xml += "</c:ser>"
            }
            if stacked && kind == "barChart" { xml += #"<c:overlap val="100"/>"# }
            if kind == "doughnutChart" { xml += #"<c:holeSize val="50"/>"# }
            if !round {
                xml += dual && group.secondary ? #"<c:axId val="3"/><c:axId val="4"/>"# : #"<c:axId val="1"/><c:axId val="2"/>"#
            }
            xml += "</c:\(group.kind)>"
        }
        if !round {
            var axes = [(numeric ? "valAx" : "catAx", 1, bars ? "l" : "b", 2), ("valAx", 2, bars ? "b" : "l", 1)]
            if dual { axes += [("catAx", 3, "t", 4), ("valAx", 4, "r", 3)] }
            for (tag, id, pos, other) in axes {
                xml += #"<c:\#(tag)><c:axId val="\#(id)"/><c:scaling><c:orientation val="minMax"/></c:scaling>"#
                if id == 3 { xml += #"<c:delete val="1"/>"# }
                xml += #"<c:axPos val="\#(pos)"/><c:crossAx val="\#(other)"/>"#
                if id == 4 { xml += #"<c:crosses val="max"/>"# }
                xml += "</c:\(tag)>"
            }
        }
        xml += "</c:plotArea>"
        if options?.has(20) != true || options?.bool(20) == true { xml += #"<c:legend><c:legendPos val="b"/></c:legend>"# }
        xml += "</c:chart></c:chartSpace>"
        let bytes = Data(xml.utf8)
        guard let root = try? XMLLite.parse(bytes), let spec = DrawingObjectReader.chart(root) else { return nil }
        let id = document.package.unusedRelationshipID()
        document.package.addedMedia[id] = .init(path: "word/charts/\(id).xml", data: bytes, fileExtension: "xml",
                                               contentType: "application/vnd.openxmlformats-officedocument.drawingml.chart+xml")
        document.unsupportedFeatures.insert(.simplifiedObjects)
        let size = message.message(1)?.message(1)?.message(2)
        return InlineImage(relationshipID: id, width: size?.float(1) ?? 360, height: size?.float(2) ?? 240, object: .chart(spec))
    }

    /// A `TSD.ImageArchive`, at the size it is shown.
    private mutating func image(_ message: ProtoMessage) -> InlineImage? {
        // Prefer the visible adjustments, then the base picture and its fallback copies.
        for field in [15, 17, 16, 11, 13, 12] {
            guard let identifier = message.reference(field), let file = archive.dataFile(identifier),
                  let image = Self.wordImage(file.data) else { continue }
            return picture(message, identifier: identifier, image: image)
        }
        return nil
    }

    private mutating func picture(_ message: ProtoMessage, identifier: UInt64, image: (Data, String, String)) -> InlineImage {
        let (data, fileExtension, contentType) = image
        let size = message.message(1)?.message(1)?.message(2)
        let natural = message.message(4) ?? message.message(9)
        let width = size?.float(1) ?? natural?.float(1) ?? 100
        let height = size?.float(2) ?? natural?.float(2) ?? 100
        let id = document.package.unusedRelationshipID()
        document.package.addedMedia[id] = DocumentPackage.AddedMedia(
            path: "word/media/pages-\(identifier).\(fileExtension)", data: data,
            fileExtension: fileExtension, contentType: contentType
        )
        var picture = InlineImage(relationshipID: id, width: width, height: height, xml: nil)
        let drawable = message.message(1)
        picture.rotation = Self.rotation(drawable?.message(1))
        if let description = drawable?.string(8), !description.isEmpty { picture.altText = description }
        if let address = drawable?.string(4), let scheme = URL(string: address)?.scheme?.lowercased(),
           ["https", "http", "mailto"].contains(scheme) {
            let link = document.package.unusedRelationshipID()
            document.package.addedLinks[link] = address
            picture.clickRelationshipID = link
        }
        mask(&picture, by: message)
        return picture
    }

    /// An image as Word reads it: PNG and JPEG as they are, anything else as PNG.
    public static func wordImage(_ data: Data) -> (Data, String, String)? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) else { return nil }
        if type.conforms(to: .png) { return (data, "png", "image/png") }
        if type.conforms(to: .jpeg) { return (data, "jpeg", "image/jpeg") }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, "png", "image/png")
        #else
        // Without ImageIO only what Word reads as it is: there is nothing to convert the rest with.
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return (data, "png", "image/png") }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return (data, "jpeg", "image/jpeg") }
        if data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) { return (data, "gif", "image/gif") }
        if data.count >= 26, data.starts(with: "BM".utf8) { return (data, "bmp", "image/bmp") }
        return nil
        #endif
    }

    // MARK: Footnotes

    private mutating func footnote(_ identifier: UInt64?) -> NoteReference? {
        guard let attachment = archive[identifier], attachment.type == PagesReader.Types.footnoteAttachment,
              let storage = archive[attachment.message.reference(2)], storage.type == PagesReader.Types.storage
        else { return nil }
        let id = document.unusedNoteID(.footnote)
        document.notes.append(Note(kind: .footnote, id: id, text: plainText(of: storage.message)))
        return NoteReference(kind: .footnote, id: id)
    }

    // MARK: Tables

    /// A `TST.TableInfoArchive`'s table, with each cell's text.
    private mutating func table(_ info: ProtoMessage) -> Table? {
        guard let model = archive[info.reference(2)], model.type == PagesReader.Types.tableModel else { return nil }
        let rowCount = Int(clamping: model.message.uint(6))
        let columnCount = Int(clamping: model.message.uint(7))
        let cellCount = rowCount.multipliedReportingOverflow(by: columnCount)
        guard rowCount > 0, columnCount > 0, !cellCount.overflow, cellCount.partialValue <= 100_000,
              let store = model.message.message(4) else { return nil }

        let defaultWidth = model.message.float(17) ?? 100
        var widths = Array(repeating: defaultWidth, count: columnCount)
        for header in archive[store.reference(2)]?.message.messages(2) ?? [] {
            let index = Int(clamping: header.uint(1))
            if widths.indices.contains(index), let size = header.float(2), size > 0 { widths[index] = size }
        }

        let lists = CellLists(
            strings: dataList(store.reference(4)), richText: dataList(store.reference(17)),
            styles: dataList(store.reference(5)),
            formats: dataList(store.reference(22)), formatsBefore2019: dataList(store.reference(11))
        )
        // Header rows and columns, footer rows and the body each have a cell style, whose fill a cell's own replaces.
        let headerRows = Int(clamping: model.message.uint(9))
        let headerColumns = Int(clamping: model.message.uint(10))
        let footerRows = Int(clamping: model.message.uint(11))
        var regionFills: [String?] = []
        for field in [19, 20, 21, 18] { regionFills.append(model.message.reference(field).flatMap { cellFill($0) } ?? nil) }
        // Each also has a paragraph style, which values are set in unless the cell gives one.
        let regionTextStyles = [25, 26, 27, 24].map { model.message.reference($0) }
        func region(row: Int, column: Int) -> Int {
            if row < headerRows { return 0 }
            if column < headerColumns { return 1 }
            if row >= rowCount - footerRows { return 2 }
            return 3
        }
        func regionFill(row: Int, column: Int) -> String? { regionFills[region(row: row, column: column)] }
        var cells = (0..<rowCount).map { row in
            (0..<columnCount).map { column in TableCell(blocks: [], shadingHex: regionFill(row: row, column: column)) }
        }
        var numbers = PagesNumbers(locale: locale)
        let formulas = dataList(store.reference(6))
        numbers.nextFormulaKey = archive[store.reference(6)]?.message.uint(2) ?? 1
        let tileStorage = store.message(3)
        let tileSize = Int(clamping: tileStorage?.optionalUInt(2) ?? 256)
        for tileEntry in tileStorage?.messages(1) ?? [] {
            let firstRow = Int(clamping: tileEntry.uint(1)).multipliedReportingOverflow(by: tileSize)
            guard !firstRow.overflow, let tile = archive[tileEntry.reference(2)]?.message else { continue }
            for (rowIndex, rowInfo) in tile.messages(5).enumerated() {
                let position = firstRow.partialValue.addingReportingOverflow(Int(clamping: rowInfo.uint(1)))
                // Pages has written both formats since 2019; older files have only the first.
                let isNew = rowInfo.has(7)
                guard !position.overflow, case let row = position.partialValue, row < rowCount, let buffer = rowInfo.bytes(isNew ? 6 : 3), let offsets = rowInfo.bytes(isNew ? 7 : 4)
                else { continue }
                // Wide rows count their offsets in fours.
                let scale = rowInfo.bool(8) == true ? 4 : 1
                for column in 0..<min(columnCount, offsets.count / 2) {
                    let at = offsets.startIndex + column * 2
                    let offset = Int(offsets[at]) | Int(offsets[at + 1]) << 8
                    let address = PagesNumbers.Position(row: row, column: column)
                    if offset == 0xffff {
                        if isNew, CellValue.hasEmptyLegacyCell(rowInfo, column: column) {
                            numbers.blanks[address] = PagesNumberFormat(kind: .automatic)
                            numbers.text[address] = ""
                        }
                        continue
                    }
                    guard buffer.startIndex + offset * scale < buffer.endIndex else { continue }
                    let bytes = buffer[(buffer.startIndex + offset * scale)...]
                    let value = isNew ? CellValue(newStorage: bytes) : CellValue(oldStorage: bytes)
                    if let value {
                        let region = region(row: row, column: column)
                        cells[row][column] = cell(
                            value, lists: lists, regionFill: regionFills[region], regionTextStyle: regionTextStyles[region]
                        )
                        if value.type == 0, isNew, bytes.first == 5, CellValue.hasEmptyLegacyCell(rowInfo, column: column),
                           bytes.dropFirst(8).prefix(4).reversed().reduce(UInt32(0), { $0 << 8 | UInt32($1) }) & ~0x7060 == 0 {
                            numbers.blanks[address] = lists.numberFormat(value) ?? PagesNumberFormat(kind: .automatic)
                            numbers.text[address] = ""
                        }
                        if value.type == 2 || value.type == 10 {
                            if isNew, let tileID = tileEntry.reference(2),
                               CellValue.hasEmptyLegacyCell(rowInfo, column: column) {
                                numbers.record(cells[row][column].id, at: .init(row: row, column: column),
                                               tile: tileID, row: rowIndex, offset: offset * scale, bytes: bytes,
                                               format: lists.numberFormat(value), formulas: formulas)
                            } else {
                                numbers.supported = false
                            }
                        }
                        if value.type == 3 || value.type == 9 {
                            numbers.text[.init(row: row, column: column)] = cells[row][column].plainText
                        }
                        if value.type == 3, let key = value.stringKey, let list = store.reference(4),
                           let tileID = tileEntry.reference(2), let entry = lists.strings[key], entry.uint(2) > 0,
                           let positions = CellValue.stringOffsets(rowInfo, column: column, key: key) {
                            body.stringCells[cells[row][column].id] = .init(
                                list: list, key: key, tile: tileID, row: rowIndex, offsets: positions
                            )
                        }
                    }
                }
            }
        }

        let grid = widths.map { Int(rounding: $0 * 20) }
        var spans = Array(repeating: Array(repeating: 1, count: columnCount), count: rowCount)
        var covered = Array(repeating: Array(repeating: false, count: columnCount), count: rowCount)
        var merges = Array(repeating: Array(repeating: TableCell.VerticalMerge?.none, count: columnCount), count: rowCount)
        let regions = mergedRegions(model.message, store: store)
        for region in regions {
            let rows = region.rows.clamped(to: 0..<rowCount)
            let columns = region.columns.clamped(to: 0..<columnCount)
            guard let top = rows.first, let left = columns.first, rows.count * columns.count > 1 else { continue }
            for row in rows {
                spans[row][left] = columns.count
                if rows.count > 1 { merges[row][left] = row == top ? .restart : .continue }
                for column in columns.dropFirst() { covered[row][column] = true }
            }
        }

        let rows = cells.enumerated().map { row, cellsInRow in
            TableRow(
                cells: cellsInRow.enumerated().compactMap { column, cell -> TableCell? in
                    guard !covered[row][column] else { return nil }
                    var cell = cell
                    cell.gridSpan = spans[row][column]
                    cell.verticalMerge = merges[row][column]
                    if cell.verticalMerge == .continue {
                        // A cell merged into the one above shows that one's fill.
                        cell.blocks = []
                        let origin = (0..<row).last { merges[$0][column] == .restart }
                        cell.shadingHex = origin.flatMap { cells[$0][column].shadingHex }
                    }
                    if cell.blocks.isEmpty { cell.blocks = [.paragraph(Paragraph())] }
                    cell.preservedPropertiesXML = Self.cellPropertiesXML(cell, width: grid[column..<(column + cell.gridSpan)].reduce(0, +))
                    return cell
                },
                isHeader: row < headerRows
            )
        }
        let table = Table(
            rows: rows, gridColumns: grid,
            preservedPropertiesXML: nil, styleID: nil, hasBorders: true
        )
        if !formulas.isEmpty && (!numbers.supported || numbers.definitions.count != formulas.count) {
            body.unresolvedFormulaTables.insert(table.id)
        }
        if numbers.supported && (!numbers.cells.isEmpty || !numbers.blanks.isEmpty) { body.numberTables[table.id] = numbers }
        let entries = tileStorage?.messages(1).sorted { $0.uint(1) < $1.uint(1) } ?? []
        let tileIDs = entries.compactMap { $0.reference(2) }
        if let id = info.reference(2), tileSize == 256, entries.count == (rowCount + 255) / 256,
           Set(tileIDs).count == entries.count, entries.enumerated().allSatisfy({ index, entry in
               guard entry.uint(1) == index, let tile = archive[entry.reference(2)], tile.type == 6002,
                     tile.message.uint(6) == 5 else { return false }
               let rows = tile.message.messages(5)
               return rows.count == min(256, rowCount - index * 256) && rows.enumerated().allSatisfy { i, row in
                   row.uint(1) == i && row.has(6) && row.has(7)
               }
           }), store.message(1)?.messages(2).count == 1,
           archive[store.message(1)?.reference(2)]?.message.messages(2).count == rowCount,
           archive[store.reference(2)]?.message.messages(2).count == columnCount,
           archive[store.reference(4)] != nil, !store.has(13),
           formulas.isEmpty || (numbers.supported && numbers.definitions.count == formulas.count),
           headerRows <= 5, footerRows <= 5, headerRows + footerRows < rowCount,
           headerColumns <= 5, headerColumns < columnCount,
           ![14, 15, 40].contains(where: { model.message.uint($0) != 0 }),
           !model.message.has(85), (model.message.message(47)?.message(2)?.messages(3).count ?? 0) == regions.count,
           archive.objects(ofType: PagesReader.Types.tableInfo).filter({ $0.object.message.reference(2) == id }).count == 1 {
            body.resizableTables[table.id] = id
            if ownsTiles(tileIDs, model: id) { body.retileableTables.insert(table.id) }
            if model.message.message(47)?.message(2) != nil, let name = model.message.string(1), UUID(uuidString: name) != nil {
                body.mergeableTables.insert(table.id)
            }
            body.tableRegions[table.id] = .init(headerColumns: headerColumns, footerRows: footerRows, fills: regionFills)
            for key in lists.styles.keys.sorted() where key <= UInt32.max {
                if let style = lists.styles[key]?.reference(4), let fill = cellFill(style) {
                    body.tableFills[table.id, default: [:]][fill ?? ""] = key
                }
            }
        }
        return table
    }

    private func ownsTiles(_ ids: [UInt64], model: UInt64) -> Bool {
        guard let path = archive.locations[model],
              let components = archive.objects(ofType: 11006).first?.object.message.messages(3) else { return false }
        let tiles = Set(ids)
        var owned = Set<UInt64>(), linked = Set<UInt64>()
        for component in components {
            guard let name = component.string(3) ?? component.string(2) else { continue }
            let location = "Index/\(name).iwa"
            let id = component.uint(1)
            if tiles.contains(id) {
                guard component.string(2) == "Tables/Tile", archive.locations[id] == location,
                      component.messages(6).isEmpty, component.messages(7).isEmpty,
                      owned.insert(id).inserted else { return false }
            }
            for reference in component.messages(6) where tiles.contains(reference.uint(1)) {
                guard location == path else { return false }
                linked.insert(reference.uint(1))
            }
        }
        let locations = Set(ids.compactMap { archive.locations[$0] })
        return owned == tiles && linked == tiles && locations.count == tiles.count &&
            !archive.locations.contains { !tiles.contains($0.key) && locations.contains($0.value) }
    }

    /// `w:tcPr` for a cell, since the writer gives a cell only its width
    /// unless it has properties of its own.
    public static func cellPropertiesXML(_ cell: TableCell, width: Int) -> String? {
        guard cell.gridSpan > 1 || cell.verticalMerge != nil || cell.shadingHex != nil else { return nil }
        var xml = "<w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/>"
        if cell.gridSpan > 1 { xml += "<w:gridSpan w:val=\"\(cell.gridSpan)\"/>" }
        switch cell.verticalMerge {
        case .restart: xml += "<w:vMerge w:val=\"restart\"/>"
        case .continue: xml += "<w:vMerge/>"
        case nil: break
        }
        if let fill = cell.shadingHex { xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(fill)\"/>" }
        return xml + "</w:tcPr>"
    }

    /// The table's merged cells, as row and column ranges.
    private func mergedRegions(_ model: ProtoMessage, store: ProtoMessage) -> [(rows: Range<Int>, columns: Range<Int>)] {
        // Since 2019, each merge is a range reference among the table's formulas.
        var regions: [(rows: Range<Int>, columns: Range<Int>)] = []
        for formula in model.message(47)?.message(2)?.messages(3) ?? [] {
            for node in formula.message(2)?.message(1)?.messages(1) ?? [] {
                guard let range = node.message(40), let columns = range.message(3), let rows = range.message(4) else { continue }
                // A damaged range, ending before it starts, merges nothing.
                func span(_ message: ProtoMessage) -> Range<Int>? {
                    let first = message.uint(1)
                    let last = message.optionalUInt(2) ?? first
                    guard first <= last, last < UInt64(Int.max) else { return nil }
                    return Int(first)..<(Int(last) + 1)
                }
                guard let rowSpan = span(rows), let columnSpan = span(columns) else { continue }
                regions.append((rowSpan, columnSpan))
            }
        }
        // Before, a map of ranges, each corner and size packed as row and column halves.
        if regions.isEmpty, let map = archive[store.reference(13)]?.message {
            for range in map.messages(1) {
                guard let origin = range.message(1)?.optionalUInt(1), let size = range.message(2)?.optionalUInt(1) else { continue }
                let row = Int(origin & 0xFFFF)
                let column = Int(origin >> 16 & 0xFFFF)
                regions.append((row..<(row + Int(size & 0xFFFF)), column..<(column + Int(size >> 16 & 0xFFFF))))
            }
        }
        return regions
    }

    /// A `TST.TableDataList`'s entries by key: their text, or the rich text they refer to.
    private func dataList(_ identifier: UInt64?) -> [UInt64: ProtoMessage] {
        Dictionary(
            (archive[identifier]?.message.messages(3) ?? []).map { ($0.uint(1), $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// The lists a table's cells refer to by key.
    private struct CellLists {
        var strings: [UInt64: ProtoMessage]
        var richText: [UInt64: ProtoMessage]
        var styles: [UInt64: ProtoMessage]
        /// Number formats, for cells in the format since 2019 and before.
        var formats: [UInt64: ProtoMessage]
        var formatsBefore2019: [UInt64: ProtoMessage]

        func numberFormat(_ value: CellValue) -> PagesNumberFormat? {
            let formats = value.isNewStorage ? formats : formatsBefore2019
            let keys = value.type == 10 ? [value.currencyFormatKey, value.numberFormatKey] : [value.numberFormatKey, value.currencyFormatKey]
            return keys.lazy.compactMap { $0.flatMap { formats[$0]?.message(6) } }.first.map(PagesNumberFormat.init)
        }
    }

    /// What a cell's storage holds.
    public struct CellValue: Sendable {
        public var type: UInt8
        public var decimal: Double?
        public var double: Double?
        public var seconds: Double?
        public var stringKey: UInt64?
        public var richKey: UInt64?
        public var styleKey: UInt64?
        /// Key in the table's styles of the paragraph style a value is set in.
        public var textStyleKey: UInt64?
        /// Keys in the table's formats of the format the cell shows a number,
        /// or an amount of money, in.
        public var numberFormatKey: UInt64?
        public var currencyFormatKey: UInt64?
        /// Key in the table's formats of the format a date is shown in.
        public var dateFormatKey: UInt64?
        /// Whether the cell is in the format Pages has written since 2019,
        /// whose formats are in a list of their own.
        public var isNewStorage = false

        /// The format Pages has written since 2019: a version byte, the
        /// value's type, flags at the eighth byte saying which values follow
        /// from the twelfth, in a fixed order.
        public init?(newStorage bytes: ArraySlice<UInt8>) {
            guard bytes.count >= 12, bytes[bytes.startIndex] >= 5 else { return nil }
            type = bytes[bytes.startIndex + 1]
            isNewStorage = true
            let flags = Self.read(bytes, 4, at: 8) ?? 0
            var offset = 12
            if flags & 0x1 != 0 { decimal = Self.decimal128(bytes, at: bytes.startIndex + offset); offset += 16 }
            if flags & 0x2 != 0 { double = Self.read(bytes, 8, at: offset).map { Double(bitPattern: $0) }; offset += 8 }
            if flags & 0x4 != 0 { seconds = Self.read(bytes, 8, at: offset).map { Double(bitPattern: $0) }; offset += 8 }
            if flags & 0x8 != 0 { stringKey = Self.read(bytes, 4, at: offset); offset += 4 }
            if flags & 0x10 != 0 { richKey = Self.read(bytes, 4, at: offset); offset += 4 }
            // A key for each flag after: the cell's style, its text style, on to its formats.
            var keys: [UInt64: UInt64] = [:]
            for bit in 5..<32 where flags & (1 << bit) != 0 {
                keys[1 << bit] = Self.read(bytes, 4, at: offset)
                offset += 4
            }
            styleKey = keys[0x20]
            textStyleKey = keys[0x40]
            numberFormatKey = keys[0x2000]
            currencyFormatKey = keys[0x4000]
            dateFormatKey = keys[0x8000]
        }

        /// The format before: the version, then the type, at the second byte
        /// from version 4 and the third before it, flags at the fifth, and the
        /// values after the keys the flags ask for.
        public init?(oldStorage bytes: ArraySlice<UInt8>) {
            guard bytes.count >= 8 else { return nil }
            let version = bytes[bytes.startIndex]
            guard (1...4).contains(version) else { return nil }
            type = bytes[bytes.startIndex + (version >= 4 ? 1 : 2)]
            let flags = Self.read(bytes, 4, at: 4) ?? 0
            var offset = (version > 1 ? 12 : 8) + (flags & (version > 1 ? 0x0D8E : 0x018E)).nonzeroBitCount * 4
            if flags & 0x200 != 0 { richKey = Self.read(bytes, 4, at: offset); offset += 4 }
            offset += (flags & (version > 1 ? 0x3000 : 0x1000)).nonzeroBitCount * 4
            if flags & 0x10 != 0 { stringKey = Self.read(bytes, 4, at: offset); offset += 4 }
            if flags & 0x20 != 0 { double = Self.read(bytes, 8, at: offset).map { Double(bitPattern: $0) }; offset += 8 }
            if flags & 0x40 != 0 { seconds = Self.read(bytes, 8, at: offset).map { Double(bitPattern: $0) }; offset += 8 }
            // From version 2, the third word's high half flags the keys of the cell's formats, which follow.
            guard version > 1, let formats = Self.read(bytes, 2, at: 10) else { return }
            for bit in 0..<16 where formats & (1 << bit) != 0 {
                let key = Self.read(bytes, 4, at: offset)
                offset += 4
                if bit == 0 { numberFormatKey = key }
                if bit == 3 { currencyFormatKey = key }
            }
        }

        static func hasEmptyLegacyCell(_ row: ProtoMessage, column: Int) -> Bool {
            guard let buffer = row.bytes(3) else { return true }
            guard let offsets = row.bytes(4), let offset = read(offsets, 2, at: column * 2) else { return false }
            if offset == 0xffff { return true }
            let base = Int(offset) * (row.bool(8) == true ? 4 : 1)
            return read(buffer, 4, at: base) == 4 && read(buffer, 8, at: base + 4) == 0
        }

        static func stringOffsets(_ row: ProtoMessage, column: Int, key: UInt64) -> [Int: Int]? {
            var positions: [Int: Int] = [:]
            for field in [3, 6] where row.has(field) {
                guard let offsets = row.bytes(field + 1), let buffer = row.bytes(field),
                      let start = read(offsets, 2, at: column * 2), start != 0xffff else { return nil }
                let base = Int(start) * (row.bool(8) == true ? 4 : 1)
                guard let version = read(buffer, 1, at: base), let type = read(buffer, 1, at: base + 1) else { return nil }
                let offset: Int
                if field == 6 {
                    guard version == 5, type == 3, let flags = read(buffer, 4, at: base + 8),
                          flags & 8 != 0, flags & ~0x21068 == 0 else { return nil }
                    offset = base + 12
                } else {
                    guard version == 4, let flags = read(buffer, 4, at: base + 4) else { return nil }
                    if type == 0 && flags == 0 { continue }
                    guard type == 3, flags & 0x10 != 0, flags & ~0x16 == 0 else { return nil }
                    offset = base + 12 + (flags & 6).nonzeroBitCount * 4
                }
                guard read(buffer, 4, at: offset) == key else { return nil }
                positions[field] = offset
            }
            return positions.isEmpty ? nil : positions
        }

        private static func read(_ bytes: ArraySlice<UInt8>, _ count: Int, at offset: Int) -> UInt64? {
            let start = bytes.startIndex + offset
            guard start + count <= bytes.endIndex else { return nil }
            return bytes[start..<(start + count)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        /// An IEEE 754 decimal128 in binary integer form, as cells store numbers.
        private static func decimal128(_ bytes: ArraySlice<UInt8>, at start: Int) -> Double? {
            guard start + 16 <= bytes.endIndex else { return nil }
            let exponent = (Int(bytes[start + 15] & 0x7F) << 7 | Int(bytes[start + 14]) >> 1) - 0x1820
            var mantissa = Double(bytes[start + 14] & 1)
            for index in stride(from: 13, through: 0, by: -1) { mantissa = mantissa * 256 + Double(bytes[start + index]) }
            let value = mantissa * pow(10, Double(exponent))
            return bytes[start + 15] & 0x80 != 0 ? -value : value
        }
    }

    private mutating func cell(
        _ value: CellValue, lists: CellLists, regionFill: String?, regionTextStyle: UInt64?
    ) -> TableCell {
        let shading = value.styleKey.flatMap { lists.styles[$0]?.reference(4) }.flatMap { cellFill($0) } ?? regionFill
        let text: String?
        switch value.type {
        case 3:
            text = value.stringKey.flatMap { lists.strings[$0]?.string(3) }
        case 9:
            if let entry = value.richKey.flatMap({ lists.richText[$0] }),
               let payload = archive[entry.reference(9)], let id = payload.message.reference(1),
               let storage = archive[id], storage.type == PagesReader.Types.storage {
                let cell = TableCell(blocks: blocks(from: storage.message), shadingHex: shading)
                if entry.uint(2) == 1 { body.cellStorage[cell.id] = id }
                return cell
            }
            text = nil
        case 0: text = ""
        case 2, 10:
            let format = lists.numberFormat(value)
            text = (value.decimal ?? value.double).map { format?.text($0, locale: locale) ?? Self.numberText($0) }
        case 5:
            let formats = value.isNewStorage ? lists.formats : lists.formatsBefore2019
            let pattern = value.dateFormatKey.flatMap { formats[$0]?.message(6)?.string(14) }
            if let seconds = value.seconds {
                text = Self.dateText(seconds, pattern: pattern, locale: locale, formatters: &dateFormatters)
            } else {
                text = nil
            }
        case 6:
            text = (value.double ?? value.decimal).map { $0 != 0 ? "TRUE" : "FALSE" }
        case 7:
            text = (value.double ?? value.seconds ?? value.decimal).map(Self.durationText)
        default:
            text = nil
        }
        guard let text else { return TableCell(blocks: [], shadingHex: shading) }
        let textStyle = value.textStyleKey.flatMap { lists.styles[$0]?.reference(4) } ?? regionTextStyle
        let (paragraphFormat, characters) = textStyle.map { paragraphStyle($0) } ?? (PagesParagraphProperties(), PagesCharacterProperties())
        var paragraph = Paragraph(properties: paragraphFormat.paragraphProperties)
        paragraph.properties.lineSpacing = paragraphFormat.lineSpacing(fontSize: characters.fontSize)
        paragraph.inlines = [Inline(.text(text), format: RunFormat(style: characters.runStyle))]
        return TableCell(blocks: [.paragraph(paragraph)], shadingHex: shading)
    }

    /// A date as a cell shows it: in the pattern the cell's format gives, or
    /// else as a short date, with the time if it has one. Pages keeps the
    /// date and time as they were typed, as seconds since 2001 in GMT, so they
    /// are shown in GMT, whatever the time zone they are read in.
    public static func dateText(
        _ seconds: Double, pattern: String?, locale: Locale, formatters: inout [String: DateFormatter]
    ) -> String {
        guard seconds.isFinite else { return "" }
        let hasTime = seconds.truncatingRemainder(dividingBy: 86400) != 0
        // Patterns as Unicode spells them are shown as they are; others, as a short date, or date and time.
        let key = pattern.flatMap { $0.isEmpty || $0.contains("%") ? nil : $0 } ?? (hasTime ? "short+time" : "short")
        let date = Date(timeIntervalSinceReferenceDate: seconds)
        if let formatter = formatters[key] { return formatter.string(from: date) }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(identifier: "GMT")
        switch key {
        case "short": formatter.dateStyle = .short
        case "short+time": formatter.dateStyle = .short; formatter.timeStyle = .short
        default: formatter.dateFormat = key
        }
        formatters[key] = formatter
        return formatter.string(from: date)
    }

    /// The fill of a `TST.CellStyleArchive`, or of the style it is a variation
    /// of: `.some(nil)` for none, and `nil` if neither says.
    private mutating func cellFill(_ identifier: UInt64) -> String?? {
        if let known = cellFills[identifier] { return known }
        var fill: String??
        var next: UInt64? = identifier
        var depth = 0
        while let current = next, let style = archive[current], depth < 32 {
            // An empty fill takes away the one the style it varies has.
            if let own = style.message.message(11)?.message(1) {
                if let color = own.message(1), color.float(6) != 0 { fill = .some(Self.hex(color)) } else { fill = .some(nil) }
                break
            }
            next = style.message.message(1)?.reference(3)
            depth += 1
        }
        cellFills[identifier] = .some(fill)
        return fill
    }

    /// A duration, kept in seconds, as Pages shows one by default: each unit
    /// from weeks to seconds it has, such as 1h 30m.
    public static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite, abs(seconds) < 1e15 else { return numberText(seconds) }
        let units: [(String, Double)] = [("w", 604_800), ("d", 86400), ("h", 3600), ("m", 60)]
        var remaining = abs(seconds)
        var parts: [String] = []
        for (name, length) in units where remaining >= length {
            let count = (remaining / length).rounded(.down)
            parts.append(numberText(count) + name)
            remaining -= count * length
        }
        // Seconds to the thousandth, as Pages keeps them.
        remaining = (remaining * 1000).rounded() / 1000
        if remaining > 0 || parts.isEmpty { parts.append(numberText(remaining) + "s") }
        return (seconds < 0 ? "-" : "") + parts.joined(separator: " ")
    }

    /// A number as Pages shows it with no format: as many places as it has.
    public static func numberText(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    // MARK: Headers and footers

    /// Gives each of the body's sections its page: the paragraph that ends
    /// at its section break, or, for the last, the document.
    private mutating func readSections(_ body: ProtoMessage) {
        let sections = AttributeTable(body.message(17))
        var previous = document.pageSetup
        for (block, character) in sectionBreaks {
            guard case .paragraph(var paragraph) = document.body[block] else { continue }
            previous = pageSetup(of: sections.object(at: character), previous: previous)
            paragraph.section = previous
            document.body[block] = .paragraph(paragraph)
        }
        document.pageSetup = pageSetup(of: sections.object(at: Int.max), previous: previous)
    }

    /// The page of a `TP.SectionArchive`: the document's, which Pages gives
    /// every section, with the section's headers and footers, from its page
    /// masters, or the section before's, if it carries them on; and where
    /// its page numbers start.
    private mutating func pageSetup(of sectionID: UInt64?, previous: PageSetup) -> PageSetup {
        var setup = previous
        let section = archive[sectionID]
        body.sectionIDs.append(section?.type == PagesReader.Types.section ? sectionID : nil)
        guard let section, section.type == PagesReader.Types.section else { return setup }
        setup.preservedXML = setup.preservedXML?.replacing(#/<w:pgNumType\b[^>]*\/>/#, with: "")
        setup.pageNumberStart = nil
        if section.message.bool(21) == true, let start = section.message.optionalUInt(22) {
            setup.pageNumberStart = Int(clamping: start)
            setup.preservedXML = (setup.preservedXML ?? "<w:sectPr></w:sectPr>").replacingOccurrences(
                of: "</w:sectPr>", with: "<w:pgNumType w:start=\"\(Int(clamping: start))\"/></w:sectPr>"
            )
        }
        guard section.message.bool(17) != true else { return setup }
        setup.headerFooters = HeaderFooterReferences()
        setup.pageNumberFormat = nil
        let masters: [(HeaderFooterKind, Int)] = [(.default, 25), (.first, 23), (.even, 24)]
        let firstPageDiffers = section.message.bool(18) == true
        let evenPagesDiffer = section.message.bool(19) == true
        for (kind, field) in masters {
            if kind == .first, !firstPageDiffers { continue }
            if kind == .even, !evenPagesDiffer { continue }
            guard let master = archive[section.message.reference(field)], master.type == PagesReader.Types.pageMaster
            else { continue }
            for isFooter in [false, true] {
                let slots = master.message.messages(isFooter ? 2 : 1).compactMap { $0.optionalUInt(1) }
                let contentWidth = setup.width - setup.marginLeft - setup.marginRight
                guard let text = headerFooter(
                    slots: slots, isFooter: isFooter, contentWidth: contentWidth, pageNumberFormat: &setup.pageNumberFormat
                ) else { continue }
                let id = document.unusedHeaderFooterID(isFooter: isFooter)
                document.headerFooters[id] = text
                for (index, slot) in slots.prefix(3).enumerated() {
                    guard let storage = archive[slot], storage.type == PagesReader.Types.storage else { continue }
                    body.marginUses[slot, default: 0] += 1
                    let column = text.paragraphPropertiesXML == nil ? 0 : index
                    if let margin = PagesMargin(id: slot, storage: storage.message, archive: archive) {
                        body.margins[id, default: [:]][column] = margin
                    }
                }
                if isFooter {
                    setup.headerFooters.footers[kind] = id
                } else {
                    setup.headerFooters.headers[kind] = id
                }
            }
        }
        setup.headerFooters.titlePage = firstPageDiffers
        // Word gives even pages headers of their own in the whole document or none of it.
        if evenPagesDiffer { document.evenAndOddHeaders = true }
        return setup
    }

    /// A header or footer from its left, centre and right parts. One part
    /// alone is aligned as its text is, or else as where it sits; several are
    /// set apart by tabs, to tab stops at the centre and right of the line,
    /// as Word sets out its own. The text takes the format the first part
    /// starts in, as a header's text is in one format.
    private mutating func headerFooter(
        slots: [UInt64], isFooter: Bool, contentWidth: Int, pageNumberFormat: inout String?
    ) -> HeaderFooterText? {
        let alignments: [ParagraphAlignment] = [.leading, .center, .trailing]
        var parts: [(slot: Int, alignment: ParagraphAlignment, text: String)] = []
        var format: RunFormat?
        for (index, identifier) in slots.prefix(3).enumerated() {
            guard let storage = archive[identifier], storage.type == PagesReader.Types.storage else { continue }
            let text = plainText(of: storage.message)
            guard !text.isEmpty else { continue }
            if format == nil {
                let styleID = AttributeTable(storage.message.message(5)).inheritedObject(at: 0)
                let base = styleID.map { paragraphStyle($0).1 } ?? PagesCharacterProperties()
                let characters = AttributeTable(storage.message.message(8)).object(at: 0).map { characterStyle($0) }
                format = RunFormat(style: base.overlaid(with: characters ?? PagesCharacterProperties()).runStyle)
            }
            for object in AttributeTable(storage.message.message(9)).objects {
                guard let field = archive[object], field.type == PagesReader.Types.pageNumber,
                      field.message.message(1)?.uint(2) != 1,
                      let format = field.message.string(4).flatMap(Self.pageNumberFormat) else { continue }
                pageNumberFormat = format
            }
            let styleID = AttributeTable(storage.message.message(5)).inheritedObject(at: 0)
            let own = styleID.flatMap { paragraphStyle($0).0.alignment }
            switch own {
            case 0, 3: parts.append((index, .leading, text))
            case 1: parts.append((index, .trailing, text))
            case 2: parts.append((index, .center, text))
            default: parts.append((index, alignments[index], text))
            }
        }
        guard let first = parts.first, let last = parts.last else { return nil }
        var text: HeaderFooterText
        if parts.count == 1 {
            text = HeaderFooterText(text: first.text, alignment: first.alignment, isFooter: isFooter)
        } else {
            // Each part in its place: one left empty still takes its tab, so the next is not drawn into its place.
            let placed = (0...last.slot).map { slot in parts.first { $0.slot == slot }?.text ?? "" }
            text = HeaderFooterText(text: placed.joined(separator: "\t"), alignment: .leading, isFooter: isFooter)
            text.paragraphPropertiesXML = """
                <w:pPr><w:tabs><w:tab w:val="center" w:pos="\(contentWidth / 2)"/>\
                <w:tab w:val="right" w:pos="\(contentWidth)"/></w:tabs></w:pPr>
                """
        }
        text.runPropertiesXML = format.flatMap { DOCXPatcher.runPropertiesXML(for: $0) }
        text.isEdited = true
        return text
    }

    // MARK: Helpers

    /// The list format Word numbers pages in for a page number's format in
    /// Pages; `nil` for 1, 2, 3.
    public static func pageNumberFormat(_ format: String) -> String? {
        switch format {
        case "lower-roman": "lowerRoman"
        case "upper-roman": "upperRoman"
        case "lower-alpha": "lowerLetter"
        case "upper-alpha": "upperLetter"
        default: nil
        }
    }

    /// Six-digit RGB for a `TSP.Color`.
    public static func hex(_ color: ProtoMessage) -> String? {
        let components: [Double]
        switch color.uint(1) {
        case 1:
            components = [color.float(3) ?? 0, color.float(4) ?? 0, color.float(5) ?? 0]
        case 2:
            let black = color.float(10) ?? 0
            components = [7, 8, 9].map { (1 - (color.float($0) ?? 0)) * (1 - black) }
        case 3:
            let white = color.float(11) ?? 0
            components = [white, white, white]
        default:
            return nil
        }
        return components.map { String(format: "%02X", Int(rounding: min(max($0, 0), 1) * 255)) }.joined()
    }

    /// Whether the typeface a PostScript name names is bold or italic.
    public static func fontTraits(_ postScriptName: String) -> (isBold: Bool, isItalic: Bool) {
        if let font = PagesFontCache.shared.installed(postScriptName) { return (font.isBold, font.isItalic) }
        // Not installed: go by the style the name ends with.
        guard let dash = postScriptName.lastIndex(of: "-") else { return (false, false) }
        let style = postScriptName[postScriptName.index(after: dash)...].lowercased()
        return (
            ["bold", "black", "heavy"].contains { style.contains($0) },
            ["italic", "oblique"].contains { style.contains($0) }
        )
    }

    /// A font's family name, as Word names fonts, from the PostScript name Pages records.
    public static func familyName(_ postScriptName: String) -> String {
        if let font = PagesFontCache.shared.installed(postScriptName) { return font.family }
        // Not installed: take the name apart as PostScript names are usually put together.
        var family = postScriptName.split(separator: "-").first.map(String.init) ?? postScriptName
        for suffix in ["PSMT", "MT", "PS"] where family.hasSuffix(suffix) && family.count > suffix.count {
            family.removeLast(suffix.count)
            break
        }
        var spaced = ""
        for (index, character) in family.enumerated() {
            if index > 0, character.isUppercase, let previous = spaced.last, previous.isLowercase { spaced.append(" ") }
            spaced.append(character)
        }
        return spaced
    }
}

private extension Int {
    /// A measurement from a file, rounded to a whole number: none for one
    /// that is not a number, and one out of range held in it, so a damaged
    /// file cannot trap.
    init(rounding value: Double) {
        self = value.isFinite ? Int(Swift.min(Swift.max(value.rounded(), -1e15), 1e15)) : 0
    }
}

/// What the installed fonts are, by PostScript name, as looking a font up
/// for every run of text is slow.
private final class PagesFontCache: @unchecked Sendable {
    static let shared = PagesFontCache()
    private let lock = NSLock()
    private var fonts: [String: (family: String, isBold: Bool, isItalic: Bool)?] = [:]

    /// The family and traits of the font a PostScript name names; `nil` if it is not installed.
    func installed(_ postScriptName: String) -> (family: String, isBold: Bool, isItalic: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        if let known = fonts[postScriptName] { return known }
        #if canImport(CoreText)
        let font = CTFontCreateWithName(postScriptName as CFString, 12, nil)
        var result: (family: String, isBold: Bool, isItalic: Bool)?
        if CTFontCopyPostScriptName(font) as String == postScriptName {
            let traits = CTFontGetSymbolicTraits(font)
            result = (CTFontCopyFamilyName(font) as String, traits.contains(.traitBold), traits.contains(.traitItalic))
        }
        #else
        // No fonts to ask: the name is taken apart instead.
        let result: (family: String, isBold: Bool, isItalic: Bool)? = nil
        #endif
        fonts[postScriptName] = .some(result)
        return result
    }
}

/// A `TSWP.ObjectAttributeTable`: objects that apply from a character index on.
private struct AttributeTable {
    private let entries: [(index: Int, object: UInt64?)]

    init(_ message: ProtoMessage?) {
        entries = (message?.messages(1) ?? []).map { (Int(clamping: $0.uint(1)), $0.reference(2)) }
    }

    /// Every object the table refers to, in order.
    var objects: [UInt64] { entries.compactMap(\.object) }

    /// The object in effect at `index`; an entry with none means none.
    func object(at index: Int) -> UInt64? {
        entry(at: index).flatMap { entries[$0].object }
    }

    /// The object in effect at `index`, where an entry with none carries on the one before.
    func inheritedObject(at index: Int) -> UInt64? {
        guard let last = entry(at: index) else { return nil }
        return entries[...last].reversed().lazy.compactMap(\.object).first
    }

    private func entry(at index: Int) -> Int? {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].index <= index { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }
}

extension WordDocument {
    /// Makes the Normal and heading styles look as a Pages document's own
    /// do, so what takes its formatting from them, such as headers,
    /// footnotes and list numbers, looks as it did in Pages.
    public mutating func adoptPagesStyles(
        body: (PagesParagraphProperties, PagesCharacterProperties)?,
        headings: [Int: (PagesParagraphProperties, PagesCharacterProperties)]
    ) {
        if let (paragraph, characters) = body {
            let id = styles.defaultParagraphStyleID ?? "Normal"
            adopt(paragraph, characters, into: id, isHeading: false)
            // Text Pages gives no colour, or black, is black, not the colour Normal now has.
            if let color = styles.styles[id]?.runStyle.colorHex, color != "000000" {
                self.body = Self.blackening(self.body, normalStyleID: id)
            }
        }
        let choices: [ParagraphStyleChoice] = [.heading1, .heading2, .heading3]
        for (level, (paragraph, characters)) in headings where choices.indices.contains(level) {
            adopt(paragraph, characters, into: choices[level].defaultID, isHeading: true)
        }
    }

    /// The blocks with the text of Normal paragraphs that has no colour of its own set in black.
    private static func blackening(_ blocks: [Block], normalStyleID: String) -> [Block] {
        blocks.map { block in
            switch block {
            case .paragraph(var paragraph):
                // Other styles' paragraphs take their style's colour, as they did in Pages.
                guard paragraph.properties.styleID == nil || paragraph.properties.styleID == normalStyleID else { return block }
                for index in paragraph.inlines.indices where paragraph.inlines[index].format.style.colorHex == nil {
                    paragraph.inlines[index].format.style.colorHex = "000000"
                }
                return .paragraph(paragraph)
            case .table(var table):
                for row in table.rows.indices {
                    for column in table.rows[row].cells.indices {
                        table.rows[row].cells[column].blocks = blackening(table.rows[row].cells[column].blocks, normalStyleID: normalStyleID)
                    }
                }
                return .table(table)
            case .preserved:
                return block
            }
        }
    }

    private mutating func adopt(
        _ paragraph: PagesParagraphProperties, _ characters: PagesCharacterProperties, into id: String, isHeading: Bool
    ) {
        guard var style = styles.styles[id] else { return }
        let run = characters.runStyle
        style.runStyle.fontName = run.fontName ?? style.runStyle.fontName
        style.runStyle.fontSize = run.fontSize ?? style.runStyle.fontSize
        // A heading's own colour is replaced even by black, which the body leaves automatic.
        if let colorHex = run.colorHex ?? (isHeading ? "000000" : nil) { style.runStyle.colorHex = colorHex }
        // Pages leaves out spacing it has none of.
        style.paragraphProperties.spacingBefore = Int(rounding: (paragraph.spaceBefore ?? 0) * 20)
        style.paragraphProperties.spacingAfter = Int(rounding: (paragraph.spaceAfter ?? 0) * 20)
        style.paragraphProperties.lineSpacing = paragraph.lineSpacing(fontSize: characters.fontSize) ?? LineSpacing(line: 240, rule: .auto)
        if isHeading {
            // Word's headings keep with the next paragraph and their lines together; Pages' only if they say so.
            style.paragraphProperties.keepNext = paragraph.keepWithNext == true ? true : nil
            style.paragraphProperties.keepLines = paragraph.keepLinesTogether == true ? true : nil
        }
        styles.styles[id] = style
    }
}
