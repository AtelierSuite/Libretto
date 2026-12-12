import AppIntents
import CoreSpotlight
import CoreTransferable
import Foundation
import LibrettoEngine
import UniformTypeIdentifiers

/// A document file Libretto has opened, as Siri and Spotlight know it.
/// Actions taking one read and save the file itself.
@available(iOS 27.3, macOS 27.3, *)
struct DocumentEntity: IndexedEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Intent.Document.Type", table: "Intents"))
    }

    static let defaultQuery = DocumentQuery()

    let id: String

    @Property(title: LocalizedStringResource("Intent.Document.Name", table: "Intents"))
    var name: String

    @Property(title: LocalizedStringResource("Intent.Document.Kind", table: "Intents"))
    var kind: String

    @Property(title: LocalizedStringResource("Intent.Document.Headings", table: "Intents"))
    var headings: [String]

    @Property(title: LocalizedStringResource("Intent.Document.WordCount", table: "Intents"))
    var wordCount: Int

    @Property(title: LocalizedStringResource("Intent.Document.Beginning", table: "Intents"))
    var beginning: String

    @Property(title: LocalizedStringResource("Intent.Document.Modified", table: "Intents"))
    var modified: Date?

    @DeferredProperty(
        title: LocalizedStringResource("Intent.Document.Text", table: "Intents"),
        authenticationPolicy: .requiresAuthentication
    )
    var text: String {
        get async throws {
            DocumentLibrary.clipped(DocumentAutomation.text(of: try DocumentLibrary.open(self).document)).text
        }
    }

    let bookmark: String
    /// The whole text, for Spotlight, when the entity is made from the document itself.
    var indexedText: String?

    init(_ record: DocumentLibrary.Record, indexedText: String? = nil) {
        id = record.id
        bookmark = record.bookmark
        self.indexedText = indexedText
        name = record.name
        kind = record.kind
        headings = record.headings
        wordCount = record.wordCount
        beginning = record.beginning
        modified = record.modified
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(kind)",
            image: .init(systemName: "doc.richtext")
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.contentDescription = beginning
        attributes.textContent = indexedText ?? beginning
        attributes.keywords = headings
        attributes.contentModificationDate = modified
        attributes.kind = kind
        return attributes
    }

    var url: URL? { DocumentLibrary.location(of: self) }
}

@available(iOS 27.3, macOS 27.3, *)
struct DocumentQuery: EntityStringQuery {
    func entities(for identifiers: [DocumentEntity.ID]) async throws -> [DocumentEntity] {
        let records = DocumentLibrary.records
        return identifiers.compactMap { id in records.first { $0.id == id }.map { DocumentEntity($0) } }
    }

    func entities(matching string: String) async throws -> [DocumentEntity] {
        let needle = string.trimmingCharacters(in: .whitespaces)
        return DocumentLibrary.records.filter { record in
            record.name.localizedStandardContains(needle)
                || record.headings.contains { $0.localizedStandardContains(needle) }
                || record.beginning.localizedStandardContains(needle)
        }.map { DocumentEntity($0) }
    }

    func suggestedEntities() async throws -> [DocumentEntity] {
        DocumentLibrary.records.map { DocumentEntity($0) }
    }
}

@available(iOS 27.3, macOS 27.3, *)
extension DocumentEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { entity in
            let document = try DocumentLibrary.open(entity).document.readingMarkdown
            return await MainActor.run { PDFExporter.data(from: document) }
        }
        DataRepresentation(exportedContentType: .plainText) { entity in
            Data(DocumentAutomation.text(of: try DocumentLibrary.open(entity).document).utf8)
        }
    }
}

/// The documents Libretto has opened, newest first, kept so Siri can find
/// one by name, heading or content and act on it while it is closed.
@available(iOS 27.3, macOS 27.3, *)
enum DocumentLibrary {
    struct Record: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var bookmark: String
        var kind: String
        var headings: [String]
        var beginning: String
        var wordCount: Int
        var modified: Date?
    }

    enum Failure: Error, LocalizedError {
        case unreachable(String)
        case readOnly(String)
        case pagesCannotKeep(String)

        var errorDescription: String? {
            switch self {
            case .unreachable(let name):
                return String(format: String(localized: "Automation.Error.Unreachable", table: "Intents"), name)
            case .readOnly(let name):
                return String(format: String(localized: "Automation.Error.ReadOnly", table: "Intents"), name)
            case .pagesCannotKeep(let name):
                return String(format: String(localized: "Automation.Error.PagesCannotKeep", table: "Intents"), name)
            }
        }
    }

    private static let recordsKey = "DocumentLibrary.Records"
    private static let currentKey = "DocumentLibrary.Current"
    private static let limit = 60
    private static let headingLimit = 40
    private static let beginningLength = 500
    private static let indexedLength = 60_000
    /// About what a request can carry back; longer text is cut short, and said to be.
    static let textLimit = 60_000

    #if os(macOS)
    private static let bookmarkCreation: URL.BookmarkCreationOptions = [.withSecurityScope]
    private static let bookmarkResolution: URL.BookmarkResolutionOptions = [.withSecurityScope]
    #else
    private static let bookmarkCreation: URL.BookmarkCreationOptions = []
    private static let bookmarkResolution: URL.BookmarkResolutionOptions = []
    #endif

    static var records: [Record] {
        guard let data = UserDefaults.standard.data(forKey: recordsKey) else { return [] }
        return (try? JSONDecoder().decode([Record].self, from: data)) ?? []
    }

    /// The document open on screen, if there is one.
    static var current: DocumentEntity? {
        guard let id = UserDefaults.standard.string(forKey: currentKey) else { return nil }
        return records.first { $0.id == id }.map { DocumentEntity($0) }
    }

    static func identifier(for url: URL) -> String { url.standardizedFileURL.path }

    static func entityIdentifier(for url: URL) -> EntityIdentifier {
        EntityIdentifier(for: DocumentEntity.self, identifier: identifier(for: url))
    }

    static func bookmark(for url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? url.bookmarkData(options: bookmarkCreation, includingResourceValuesForKeys: nil, relativeTo: nil))?
            .base64EncodedString()
    }

    static func resolve(_ bookmark: String) -> (url: URL, isStale: Bool)? {
        guard let data = Data(base64Encoded: bookmark) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: bookmarkResolution,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    static func contentType(of url: URL) -> UTType {
        (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension) ?? .openXMLDocument
    }

    /// What kind of document a file is, in words.
    static func kind(of document: WordDocument, type: UTType) -> String {
        if type.conforms(to: .markdownDocument) { return String(localized: "Intent.Kind.Markdown", table: "Intents") }
        if type.conforms(to: .pagesDocument) || type.conforms(to: .pagesPackage) {
            return String(localized: "Intent.Kind.Pages", table: "Intents")
        }
        if let language = document.sourceLanguage {
            return language == .plainText ? String(localized: "Intent.Kind.PlainText", table: "Intents") : language.displayName
        }
        if type.conforms(to: .plainText) { return String(localized: "Intent.Kind.PlainText", table: "Intents") }
        return String(localized: "Intent.Kind.Word", table: "Intents")
    }

    static func clipped(_ text: String) -> (text: String, isClipped: Bool) {
        guard text.count > textLimit else { return (text, false) }
        return (String(text.prefix(textLimit)), true)
    }

    static func record(for document: WordDocument, at url: URL, text: String) -> Record? {
        guard let bookmark = bookmark(for: url) else { return nil }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let beginning = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return Record(
            id: identifier(for: url), name: url.deletingPathExtension().lastPathComponent, bookmark: bookmark,
            kind: kind(of: document, type: contentType(of: url)),
            headings: Array(DocumentAutomation.outline(of: document).prefix(headingLimit)),
            beginning: String(beginning.prefix(beginningLength)), wordCount: document.wordCount, modified: modified
        )
    }

    /// Notes a document that has been opened, saved or closed, and hands it
    /// to Spotlight with its text. The text is read off the main thread.
    static func remember(_ document: WordDocument, at url: URL, isCurrent: Bool? = nil) {
        if isCurrent == true { makeCurrent(url) } else if isCurrent == false { resignCurrent(url) }
        Task.detached(priority: .utility) { index(document, at: url) }
    }

    private static func index(_ document: WordDocument, at url: URL) {
        let text = DocumentAutomation.text(of: document)
        guard let record = record(for: document, at: url, text: text), store(record) else { return }
        let entity = DocumentEntity(record, indexedText: String(text.prefix(indexedLength)))
        Task { try? await CSSearchableIndex.default().indexAppEntities([entity]) }
    }

    static func makeCurrent(_ url: URL) {
        UserDefaults.standard.set(identifier(for: url), forKey: currentKey)
    }

    /// Notes that a document has left the screen, unless another took its place.
    static func resignCurrent(_ url: URL) {
        guard UserDefaults.standard.string(forKey: currentKey) == identifier(for: url) else { return }
        UserDefaults.standard.removeObject(forKey: currentKey)
    }

    private static let lock = NSLock()

    /// Keeps a record, newest first, in place of any for the same file under
    /// an earlier name. Returns whether anything changed.
    @discardableResult
    static func store(_ record: Record) -> Bool {
        let changed = lock.withLock {
            let existing = records
            if let kept = existing.first(where: { $0.id == record.id }), kept == record { return false }
            var all = existing.filter { $0.id != record.id }
            let renamed = all.filter { resolve($0.bookmark).map { identifier(for: $0.url) } == record.id }.map(\.id)
            all.removeAll { renamed.contains($0.id) }
            all.insert(record, at: 0)
            save(all, dropping: renamed)
            return true
        }
        if changed { LibrettoShortcuts.updateAppShortcutParameters() }
        return changed
    }

    /// Writes the records, keeping the newest, and takes those dropped out of Spotlight.
    private static func save(_ all: [Record], dropping removed: [String] = []) {
        let dropped = removed + all.dropFirst(limit).map(\.id)
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(all.prefix(limit))), forKey: recordsKey)
        guard !dropped.isEmpty else { return }
        Task.detached {
            try? await CSSearchableIndex.default().deleteAppEntities(identifiedBy: dropped, ofType: DocumentEntity.self)
        }
    }

    /// Where a document's file is now. A file that moved or was renamed keeps
    /// its record, under its new name, and a stale bookmark is renewed.
    static func location(of entity: DocumentEntity) -> URL? {
        // A file saved over by replacing it is no longer the one its bookmark knew, but is where it was.
        let fallback = URL(filePath: entity.id)
        guard let (url, stale) = resolve(entity.bookmark)
                ?? (FileManager.default.isReadableFile(atPath: fallback.path) ? (fallback, true) : nil) else { return nil }
        let id = identifier(for: url)
        guard stale || id != entity.id, let bookmark = bookmark(for: url) else { return url }
        lock.withLock {
            var all = records
            guard let index = all.firstIndex(where: { $0.id == entity.id }) else { return }
            all[index].id = id
            all[index].bookmark = bookmark
            all[index].name = url.deletingPathExtension().lastPathComponent
            let record = all[index]
            all.removeAll { $0.id == id && $0 != record }
            save(all, dropping: entity.id == id ? [] : [entity.id])
        }
        if UserDefaults.standard.string(forKey: currentKey) == entity.id {
            UserDefaults.standard.set(id, forKey: currentKey)
        }
        return url
    }

    /// The document an action names, or the one on screen when it names
    /// none. With neither, `ask` is thrown so Siri asks which one to use.
    static func target(_ entity: DocumentEntity?, else ask: @autoclosure () -> Error) throws -> DocumentEntity {
        guard let entity = entity ?? current else { throw ask() }
        return entity
    }

    /// Reads a document's file. Changes waiting in an open copy are saved
    /// first, since the read is coordinated.
    static func open(_ entity: DocumentEntity) throws -> (document: WordDocument, type: UTType) {
        guard let url = entity.url else { throw Failure.unreachable(entity.name) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = contentType(of: url)
        var coordinationError: NSError?
        var result: Result<WordDocument, Error> = .failure(Failure.unreachable(entity.name))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { target in
            result = Result { try DocumentFile.read(FileWrapper(url: target), contentType: type) }
        }
        if let coordinationError { throw coordinationError }
        return (try result.get(), type)
    }

    /// Reads a document, changes it and saves it in place, all under one
    /// coordinated access so an open copy neither loses nor overwrites the
    /// change. Returns whatever `change` returns.
    @discardableResult
    static func change<T>(_ entity: DocumentEntity, _ change: (inout WordDocument) throws -> T) throws -> T {
        guard let url = entity.url else { throw Failure.unreachable(entity.name) }
        let type = contentType(of: url)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var outcome: Result<(T, WordDocument), Error> = .failure(Failure.unreachable(entity.name))
        NSFileCoordinator().coordinate(
            readingItemAt: url, options: [], writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { readURL, writeURL in
            outcome = Result {
                var document = try DocumentFile.read(FileWrapper(url: readURL), contentType: type)
                let isPages = type.conforms(to: .pagesDocument) || type.conforms(to: .pagesPackage)
                // Only what saves back into its own file: not a Pages '09 document, say.
                guard document.importedFormat == nil || document.pagesSource?.body != nil else {
                    throw Failure.readOnly(entity.name)
                }
                let value = try change(&document)
                if isPages, PagesWriter.hasUnsavableChanges(document) { throw Failure.pagesCannotKeep(entity.name) }
                let wrapper = try DocumentFile.fileWrapper(for: document, contentType: type)
                // Written over in place, a file keeps its identity, and with it the bookmarks that lead to it.
                if let contents = wrapper.regularFileContents {
                    try contents.write(to: writeURL)
                } else {
                    try wrapper.write(to: writeURL, options: .atomic, originalContentsURL: readURL)
                }
                return (value, document)
            }
        }
        if let coordinationError { throw coordinationError }
        let (value, document) = try outcome.get()
        index(document, at: url)
        return value
    }

    /// Saves a new document in the app's own folder, under a name no other file there has.
    static func create(_ document: WordDocument, named name: String, format: DocumentFile.Format) throws -> DocumentEntity {
        let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let stem = name.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>"))
            .joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = stem.isEmpty ? String(localized: "Document.DefaultName") : stem
        var url = folder.appending(path: base + "." + format.fileExtension)
        var number = 1
        while FileManager.default.fileExists(atPath: url.path) {
            number += 1
            url = folder.appending(path: "\(base) \(number).\(format.fileExtension)")
        }
        try DocumentFile.data(for: document, format: format).write(to: url, options: .withoutOverwriting)
        let text = DocumentAutomation.text(of: document)
        guard let record = record(for: document, at: url, text: text) else { throw Failure.unreachable(base) }
        store(record)
        let entity = DocumentEntity(record, indexedText: String(text.prefix(indexedLength)))
        Task { try? await CSSearchableIndex.default().indexAppEntities([entity]) }
        return DocumentEntity(record)
    }
}
