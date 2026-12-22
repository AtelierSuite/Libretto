import Foundation

/// What a Pages document was read from, kept to save edits back into it.
public struct PagesSource: Equatable, Sendable {
    public enum Original: Sendable {
        /// A document saved as a single file: the ZIP it was.
        case archive(Data)
        /// A package: its files, by their paths within it.
        case files([String: Data])
    }

    public var original: Original
    /// Where the body's content came from, if Libretto can write it back:
    /// not for one from Pages '09.
    public var body: PagesBody?
    /// Told apart by identity, as what was read never changes.
    private let identity = UUID()

    public init(original: Original, body: PagesBody? = nil) {
        self.original = original
        self.body = body
    }

    public static func == (lhs: PagesSource, rhs: PagesSource) -> Bool {
        lhs.identity == rhs.identity
    }

    /// The package's files, every one of them, as the readers lay them out.
    public func files() throws -> [String: Data] {
        switch original {
        case .archive(let data): try PagesReader.unwrapped(ZipArchive.entries(in: data))
        case .files(let files): try PagesReader.unwrapped(files)
        }
    }
}

/// Where a Pages document's body text, and what is set in it, came from.
public struct PagesBody: Sendable {
    // Page-layout documents can consist entirely of placed objects.
    public var storage: UInt64?
    /// The attachment each picture came from, by its relationship ID.
    public var images: [String: UInt64] = [:]
    struct StringCell: Sendable {
        let list: UInt64
        let key: UInt64
        let tile: UInt64
        let row: Int
        let offsets: [Int: Int]
    }

    var margins: [String: [Int: PagesMargin]] = [:]
    var marginUses: [UInt64: Int] = [:]
    var sectionIDs: [UInt64?] = []
    var isPageLayout = false
    struct TableRegions: Sendable {
        let headerColumns, footerRows: Int
        let fills: [String?]
    }

    var tableRegions: [UUID: TableRegions] = [:]
    var tableFills: [UUID: [String: UInt64]] = [:]
    var mergeableTables: Set<UUID> = []
    var retileableTables: Set<UUID> = []
    var resizableTables: [UUID: UInt64] = [:]
    var unresolvedFormulaTables: Set<UUID> = []
    var numberTables: [UUID: PagesNumbers] = [:]
    var stringCells: [UUID: StringCell] = [:]
    var cellStorage: [UUID: UInt64] = [:]
    var croppablePictures: Set<String> = []
    var replaceablePictures: Set<String> = []
    var pictureObjects: [String: UInt64] = [:]
    /// The attachment each table came from, by the table's ID.
    public var tables: [UUID: UInt64] = [:]
    /// The footnote attachment each note came from, by the note's ID.
    public var notes: [String: UInt64] = [:]
    /// The hyperlink field each link came from, by its relationship ID.
    public var links: [String: UInt64] = [:]
    var bookmarks: Set<UInt64> = []
    var hasOpaqueBookmarks = false
    /// The list style each list came from, by its numbering ID.
    public var lists: [Int: UInt64] = [:]
    /// The comment each highlight became, by the highlight's identifier.
    public var comments: [UInt64: String] = [:]
    var commentRecords: [String: UInt64] = [:]
    var authorStorage: UInt64?
    /// The paragraphs and tables that carry on the Pages paragraph before
    /// them, as the text after a table set in a paragraph does.
    public var continuations: Set<UUID> = []
    /// Paragraphs added for Word's sake, which stand for no text in Pages.
    public var additions: Set<UUID> = []
    /// The document as read, to tell what has changed since.
    public var original: PagesOriginal?

    public init(
        storage: UInt64 = 0,
        images: [String: UInt64] = [:],
        tables: [UUID: UInt64] = [:],
        notes: [String: UInt64] = [:],
        links: [String: UInt64] = [:],
        lists: [Int: UInt64] = [:],
        comments: [UInt64: String] = [:],
        continuations: Set<UUID> = [],
        additions: Set<UUID> = [],
        original: PagesOriginal? = nil
    ) {
        self.storage = storage
        self.images = images
        self.tables = tables
        self.notes = notes
        self.links = links
        self.lists = lists
        self.comments = comments
        self.continuations = continuations
        self.additions = additions
        self.original = original
    }
}

/// A document as it was read, kept whole.
public final class PagesOriginal: Sendable {
    public let document: WordDocument

    public init(_ document: WordDocument) {
        self.document = document
    }
}

extension ProtoMessage {
    func remappingTextOffsets(in tables: [Int], from old: [Int], to new: [Int]) -> ProtoMessage? {
        guard old.count == new.count else { return nil }
        let mapping = Dictionary(zip(old, new), uniquingKeysWith: { first, _ in first })
        var message = self
        for field in tables {
            guard var table = message.message(field) else { continue }
            var entries = table.messages(1)
            var changed = false
            for i in entries.indices {
                let index = Int(clamping: entries[i].uint(1))
                guard let updated = mapping[index] else { return nil }
                if updated != index {
                    entries[i].set(1, .varint(UInt64(updated)))
                    changed = true
                }
            }
            guard changed else { continue }
            table.replace(1, withMessages: entries)
            message.set(field, message: table)
        }
        return message
    }
}

struct PagesMargin: Sendable {
    let id: UInt64
    let storage: ProtoMessage
    let fields: [String]
    let runs: [String]
    private static let tables = PagesTextBoxes.tables + [9]

    init?(id: UInt64, storage: ProtoMessage, archive: IWorkArchive) {
        let raw = storage.strings(3).joined()
        guard !raw.isEmpty, storage.fields.allSatisfy({ [1, 2, 3, 10].contains($0.number) || Self.tables.contains($0.number) }) else { return nil }
        let runs = raw.components(separatedBy: "\u{fffc}")
        guard runs.allSatisfy(Self.valid) else { return nil }
        let offsets = Self.offsets(runs)
        let attachments = storage.message(9)?.messages(1) ?? []
        guard attachments.count == runs.count - 1 else { return nil }
        var fields: [String] = []
        for (index, entry) in attachments.enumerated() {
            guard entry.uint(1) == UInt64(offsets[2 * index + 1]), let field = archive[entry.reference(2)],
                  field.type == PagesReader.Types.pageNumber else { return nil }
            fields.append(field.message.message(1)?.uint(2) == 1 ? HeaderFooterText.pageCountPlaceholder : HeaderFooterText.pageNumberPlaceholder)
        }
        let boundaries = Set(offsets)
        for number in Self.tables where storage.has(number) {
            guard storage.fields.count(where: { $0.number == number }) == 1, let table = storage.message(number),
                  table.messages(1).count == table.fields.count(where: { $0.number == 1 }),
                  table.messages(1).allSatisfy({ boundaries.contains(Int(clamping: $0.uint(1))) }) else { return nil }
        }
        self.id = id
        self.storage = storage
        self.fields = fields
        self.runs = runs
    }

    static func valid(_ text: String) -> Bool {
        !text.contains(HeaderFooterText.pageNumberPlaceholder) && !text.contains(HeaderFooterText.pageCountPlaceholder)
            && !text.unicodeScalars.contains { $0.value < 32 || $0.value == 0xfffc || CharacterSet.newlines.contains($0) }
    }

    private static func offsets(_ runs: [String]) -> [Int] {
        var offsets: [Int] = []
        var start = 0
        for run in runs {
            let end = start + run.utf16.count
            offsets += [start, end]
            start = end + 1
        }
        return offsets
    }

    func split(_ text: String) -> [String]? {
        var remaining = text[...]
        var parts: [String] = []
        for field in fields {
            guard let range = remaining.range(of: field) else { return nil }
            parts.append(String(remaining[..<range.lowerBound]))
            remaining = remaining[range.upperBound...]
        }
        parts.append(String(remaining))
        guard parts.indices.allSatisfy({ parts[$0].isEmpty == runs[$0].isEmpty && Self.valid(parts[$0]) }) else { return nil }
        return parts
    }

    func writing(_ text: String) -> ProtoMessage? {
        guard let parts = split(text) else { return nil }
        guard var result = storage.remappingTextOffsets(in: Self.tables, from: Self.offsets(runs), to: Self.offsets(parts)) else { return nil }
        result.set(3, .bytes(Array(parts.joined(separator: "\u{fffc}").utf8)[...]))
        return result
    }
}

extension WordDocument {
    func pagesMarginChanges() -> [UInt64: ProtoMessage]? {
        guard let source = pagesSource?.body, let original = source.original?.document,
              headerFooters.keys == original.headerFooters.keys else { return nil }
        var changes: [UInt64: ProtoMessage] = [:]
        for (id, part) in headerFooters {
            guard var old = original.headerFooters[id], old != part else { continue }
            let before = old.text.components(separatedBy: "\t")
            let after = part.text.components(separatedBy: "\t")
            old.text = part.text
            guard old == part, before.count == after.count else { return nil }
            for i in before.indices where before[i] != after[i] {
                guard let margin = source.margins[id]?[i], source.marginUses[margin.id] == 1,
                      let updated = margin.writing(after[i]) else { return nil }
                changes[margin.id] = updated
            }
        }
        return changes
    }

    func pagesMarginRuns(_ id: String) -> [(column: Int, run: Int, text: String)] {
        guard let source = pagesSource?.body, !source.isPageLayout, let part = headerFooters[id] else { return [] }
        var result: [(Int, Int, String)] = []
        for (column, text) in part.text.components(separatedBy: "\t").enumerated() {
            guard let margin = source.margins[id]?[column], source.marginUses[margin.id] == 1,
                  let runs = margin.split(text) else { continue }
            for i in runs.indices where !runs[i].isEmpty { result.append((column, i, runs[i])) }
        }
        return result
    }

    mutating func editPagesMargin(_ id: String, index: Int, value: String) -> Bool {
        let runs = pagesMarginRuns(id)
        guard runs.indices.contains(index), !value.isEmpty, PagesMargin.valid(value), let part = headerFooters[id] else { return false }
        let target = runs[index]
        var columns = part.text.components(separatedBy: "\t")
        guard let margin = pagesSource?.body?.margins[id]?[target.column], var parts = margin.split(columns[target.column]) else { return false }
        parts[target.run] = value
        columns[target.column] = parts.enumerated().map { i, text in text + (i < margin.fields.count ? margin.fields[i] : "") }.joined()
        headerFooters[id]?.text = columns.joined(separator: "\t")
        return true
    }
}
