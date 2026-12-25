import AppKit
import LibrettoEngine
import MCP
import UniformTypeIdentifiers

/// What an assistant can do with the documents open in windows, the ones under
/// Open Recent, and the ones in the folders added in Settings.
@MainActor
enum MCPTools {
    typealias Arguments = [String: Value]

    struct Failure: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }
    }

    nonisolated static let textLimit = 60_000

    static func call(_ parameters: CallTool.Parameters, on server: MCPServerManager) async -> CallTool.Result {
        let arguments = parameters.arguments ?? [:]
        do {
            try checkIsAllowed(parameters.name, on: server)
            switch parameters.name {
            case "list_documents": return try list(on: server)
            case "list_folder": return try listFolder(arguments, on: server)
            case "get_outline": return try outline(arguments)
            case "read_document": return try read(arguments)
            case "find_in_document": return try find(arguments)
            case "render_page": return try renderPage(arguments)
            case "open_document": return try await open(arguments, on: server)
            case "create_document": return try create(arguments)
            case "save_document": return try await save(arguments, on: server)
            case "export_document": return try export(arguments, on: server)
            case "add_to_document": return try add(arguments)
            case "replace_text": return try replace(arguments)
            case "rewrite_document": return try rewrite(arguments)
            default: throw Failure("There is no tool called \(parameters.name).")
            }
        } catch {
            return CallTool.Result(content: [text(error.localizedDescription)], isError: true)
        }
    }

    /// The client may have left, or the settings changed, while a call waited its turn.
    private static func checkIsAllowed(_ tool: String, on server: MCPServerManager) throws {
        try Task.checkCancellation()
        guard server.isEnabled else { throw Failure("Libretto’s MCP server has been turned off.") }
        if server.isReadOnly, all.first(where: { $0.name == tool })?.annotations.readOnlyHint != true {
            throw Failure("Libretto is in read-only mode, so \(tool) isn’t available. "
                + "The person can turn Read-Only Mode off in Libretto > Settings > MCP.")
        }
    }

    // MARK: - Documents

    /// Front to back, with any whose windows are out of sight at the end.
    private static var documents: [Document] {
        let ordered = NSApp.orderedDocuments.compactMap { $0 as? Document }
        let others = NSDocumentController.shared.documents.compactMap { $0 as? Document }
        return ordered + others.filter { !ordered.contains($0) }
    }

    /// Those under File > Open Recent that are not open already.
    private static var recents: [URL] {
        let open = documents.compactMap(\.fileURL)
        return NSDocumentController.shared.recentDocumentURLs.filter { recent in
            !open.contains { MCPPath.isSame($0, recent) }
        }
    }

    private static func document(_ arguments: Arguments, isRequired: Bool = false) throws -> Document {
        guard let name = optional("document", in: arguments) else {
            guard !isRequired else { throw Failure("document is required.") }
            guard let front = documents.first else { throw Failure("No document is open.") }
            return front
        }
        let wanted = MCPPath.location(name)
        if let document = documents.first(where: { $0.unsavedID == name || isSame($0.fileURL, wanted) }) {
            return document
        }
        throw Failure(recents.contains { isSame($0, wanted) }
            ? "That document isn’t open. Open it with open_document first."
            : "No document open in Libretto is called \(name). Use list_documents to see which are.")
    }

    private static func isSame(_ first: URL?, _ second: URL?) -> Bool {
        guard let first, let second else { return false }
        return MCPPath.isSame(first, second)
    }

    private static func content(of document: Document) -> WordDocument {
        document.flushEditor?()
        return document.content
    }

    private static func entry(for document: Document) -> Arguments {
        [
            "document": .string(document.fileURL?.path ?? document.unsavedID),
            "name": .string(document.displayName),
            "has_file": .bool(document.fileURL != nil),
            "has_unsaved_changes": .bool(document.isDocumentEdited),
        ]
    }

    private static func list(on server: MCPServerManager) throws -> CallTool.Result {
        server.renewFolders()
        let open = documents
        return try json([
            "open": .array(open.map { document in
                var entry = entry(for: document)
                entry["is_in_front"] = .bool(document === open.first)
                return .object(entry)
            }),
            "recent": .array(recents.map {
                .object(["document": .string($0.path), "name": .string($0.lastPathComponent)])
            }),
            "folders": .array(server.folders.map { .string($0.path) }),
            "read_only": .bool(server.isReadOnly),
        ])
    }

    private static func listFolder(_ arguments: Arguments, on server: MCPServerManager) throws -> CallTool.Result {
        try withItem(at: try required("folder", in: arguments), on: server) { folder, scope in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .contentModificationDateKey]
            let items = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            var documents: [Value] = []
            var folders: [Value] = []
            for item in items {
                // A link can lead out of the folder, or nowhere.
                guard let target = MCPPath.item(at: item, in: scope) else { continue }
                let values = try? target.resourceValues(forKeys: keys)
                if values?.isDirectory == true, values?.isPackage != true {
                    folders.append(.string(item.path))
                } else if DocumentFile.Format(filename: item.lastPathComponent) != nil {
                    var entry: Arguments = ["document": .string(item.path), "name": .string(item.lastPathComponent)]
                    entry["modified"] = (values?.contentModificationDate).map { .string($0.formatted(.iso8601)) }
                    documents.append(.object(entry))
                }
            }
            let limit = 500
            return try json([
                "documents": .array(Array(documents.prefix(limit))), "document_count": .int(documents.count),
                "folders": .array(Array(folders.prefix(limit))), "folder_count": .int(folders.count),
            ])
        }
    }

    /// Finds what a path leads to in the folders added in Settings, and uses
    /// it while its folder can be reached.
    private static func withItem<T>(
        at path: String, on server: MCPServerManager, _ use: (_ item: URL, _ folder: URL) throws -> T
    ) throws -> T {
        server.renewFolders()
        for folder in server.folders {
            guard let location = MCPPath.location(path), let scope = folder.url else { continue }
            let access = ScopedAccess(scope)
            defer { withExtendedLifetime(access) {} }
            if let item = MCPPath.item(at: location, in: scope) { return try use(item, scope) }
        }
        throw Failure("\(path) is hidden, or isn’t in a folder Libretto allows. "
            + "The person can add its folder in Libretto > Settings > MCP.")
    }

    private static func open(_ arguments: Arguments, on server: MCPServerManager) async throws -> CallTool.Result {
        let name = try required("document", in: arguments)
        // A window coming to the front would take the keys being typed in another.
        try checkIsFree(NSApp.windows)
        if let document = try? document(arguments) {
            document.showWindows()
            return try json(entry(for: document))
        }
        let wanted = MCPPath.location(name)
        let url: URL
        let scope: URL
        if let recent = recents.first(where: { isSame($0, wanted) }) {
            (url, scope) = (recent, recent)
        } else {
            (url, scope) = try withItem(at: name, on: server) { ($0, $1) }
        }
        let access = ScopedAccess(scope)
        let (opened, wasOpen) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        guard let document = opened as? Document else { throw Failure("\(url.lastPathComponent) couldn’t be opened.") }
        // The document reads and saves the file for as long as it is open. One converted from it no longer needs it.
        if !wasOpen, document.fileURL != nil { document.access = access }
        return try json(entry(for: document))
    }

    /// Refuses to get in the way while the person is in the middle of something in `windows`.
    static func checkIsFree(_ windows: [NSWindow]) throws {
        guard NSApp.modalWindow == nil, windows.allSatisfy({ $0.attachedSheet == nil }) else {
            throw Failure("Libretto has a dialog open. Ask the person to close it, then try again.")
        }
        guard !TypingMonitor.shared.isTyping(in: windows) else {
            throw Failure("The person is typing in Libretto. Wait a few seconds, then try again.")
        }
    }

    private static func create(_ arguments: Arguments) throws -> CallTool.Result {
        let name = try required("name", in: arguments)
        try checkIsFree(NSApp.windows)
        let text = arguments["text"]?.stringValue ?? ""
        let type: UTType
        let content: WordDocument
        switch optional("format", in: arguments) ?? "docx" {
        case "docx":
            type = .openXMLDocument
            content = text.isEmpty ? WordDocument() : MarkdownReader.document(from: text)
        case "md":
            type = .markdownDocument
            content = try DocumentFile.read(Data(text.utf8), format: .markdown)
        case "txt":
            type = .plainText
            content = try DocumentFile.read(Data(text.utf8), format: .plainText)
        case let other:
            throw Failure("\(other) is not a format this can make.")
        }
        let controller = NSDocumentController.shared
        guard let document = try controller.makeUntitledDocument(ofType: type.identifier) as? Document else {
            throw Failure("A new document couldn’t be made.")
        }
        document.start(with: content, named: name)
        controller.addDocument(document)
        document.makeWindowControllers()
        document.showWindows()
        return try json(entry(for: document))
    }

    private static func save(_ arguments: Arguments, on server: MCPServerManager) async throws -> CallTool.Result {
        var document = try document(arguments, isRequired: true)
        try document.checkIsFree()
        // Until a save under way is done, its own writing looks like something else changing the file.
        while document.isBeingSaved {
            try await Task.sleep(for: .milliseconds(20))
            try checkIsAllowed("save_document", on: server)
            document = try self.document(arguments, isRequired: true)
            try document.checkIsFree()
        }
        document.flushEditor?()
        guard let url = document.fileURL, let type = document.fileType else {
            throw Failure("The document hasn’t been saved before. The person has to choose where with File > Save.")
        }
        guard !document.isFileChangedElsewhere else {
            throw Failure("Something else has changed the file since Libretto read it, so it wasn’t saved over. "
                + "The person can choose what to keep with File > Save.")
        }
        // Not only when marked edited: AppKit marks a document a moment after a change.
        try await document.save(to: url, ofType: type, for: .saveOperation)
        return try json(entry(for: document))
    }

    /// Writes a copy into one of the folders, never over another file.
    private static func export(_ arguments: Arguments, on server: MCPServerManager) throws -> CallTool.Result {
        let document = try document(arguments, isRequired: true)
        let content = content(of: document)
        let format = try required("format", in: arguments)
        let data: Data
        switch format {
        case "pdf": data = PDFExporter.data(from: content.readingMarkdown)
        case "docx": data = try DocumentFile.data(for: content, format: .word)
        case "md": data = try DocumentFile.data(for: content, format: .markdown)
        case "txt": data = try DocumentFile.data(for: content, format: .plainText)
        default: throw Failure("\(format) is not a format this can export.")
        }
        let given = optional("name", in: arguments)
            ?? document.fileURL?.deletingPathExtension().lastPathComponent ?? document.displayName ?? ""
        let name = given.components(separatedBy: CharacterSet(charactersIn: "/:").union(.controlCharacters)).joined(separator: "-")
        return try withItem(at: try required("folder", in: arguments), on: server) { folder, _ in
            guard try folder.resourceValues(forKeys: [.isPackageKey]).isPackage != true else {
                throw Failure("\(folder.lastPathComponent) is a document, not a folder.")
            }
            let url = folder.appending(path: "\(name).\(format)")
            do {
                try data.write(to: url, options: .withoutOverwriting)
            } catch CocoaError.fileWriteFileExists {
                throw Failure("\(url.lastPathComponent) already exists there. Give another name.")
            }
            return try json(["path": .string(url.path)])
        }
    }

    // MARK: - Reading

    private static func outline(_ arguments: Arguments) throws -> CallTool.Result {
        let document = try document(arguments)
        let content = content(of: document)
        var entry = entry(for: document)
        entry["headings"] = .array(DocumentAutomation.outline(of: content).map { .string($0) })
        entry["word_count"] = .int(content.wordCount)
        entry["comment_count"] = .int(content.comments.count)
        entry["tracks_changes"] = .bool(content.trackRevisions)
        if let protection = content.protection { entry["protection"] = .string(protection.mode.rawValue) }
        return try json(entry)
    }

    private static func read(_ arguments: Arguments) throws -> CallTool.Result {
        let document = try document(arguments)
        let content = content(of: document)
        let whole: String
        if let section = optional("section", in: arguments) {
            whole = DocumentAutomation.text(of: content, blocks: try DocumentAutomation.section(named: section, in: content))
        } else {
            whole = DocumentAutomation.text(of: content)
        }
        let offset = max(0, try integer("offset", in: arguments) ?? 0)
        let limit = min(max(1, try integer("limit", in: arguments) ?? textLimit), textLimit)
        let part = String(whole.dropFirst(offset).prefix(limit))
        let total = whole.count
        var entry = entry(for: document)
        entry["total_characters"] = .int(total)
        if offset + part.count < total { entry["next_offset"] = .int(offset + part.count) }
        return CallTool.Result(content: [text(try encoded(entry)), text(part)])
    }

    private static func find(_ arguments: Arguments) throws -> CallTool.Result {
        let query = try required("query", in: arguments)
        let limit = 50
        let matches = DocumentAutomation.find(query, in: content(of: try document(arguments)), limit: limit + 1)
        return try json([
            "matches": .array(matches.prefix(limit).map { .string($0) }), "has_more": .bool(matches.count > limit),
        ])
    }

    private static func renderPage(_ arguments: Arguments) throws -> CallTool.Result {
        let number = try integer("page", in: arguments) ?? 1
        let pages = PrintedPages(document: content(of: try document(arguments)).readingMarkdown)
        guard number >= 1, number <= pages.count else {
            throw Failure("There is no page \(number). The document has \(pages.count).")
        }
        let size = pages.sizes[number - 1]
        let scale = min(2, 1500 / max(size.width, size.height, 1))
        guard let image = pages.image(number - 1, scale: scale),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure("Page \(number) couldn’t be drawn.")
        }
        return CallTool.Result(content: [
            text(try encoded(["page": .int(number), "page_count": .int(pages.count)])),
            .image(png, mimeType: "image/png"),
        ])
    }

    // MARK: - Editing

    private static func add(_ arguments: Arguments) throws -> CallTool.Result {
        let text = try required("text", in: arguments)
        let section = optional("section", in: arguments)
        return try edit(arguments) { document in
            try DocumentAutomation.append(text, to: &document, inSection: section)
            return [:]
        }
    }

    private static func replace(_ arguments: Arguments) throws -> CallTool.Result {
        let find = try required("find", in: arguments)
        guard let replacement = arguments["replacement"]?.stringValue else {
            throw Failure("replacement is required. It can be empty, to delete the text.")
        }
        let replacesAll = arguments["replace_all"]?.boolValue ?? false
        return try edit(arguments) { document in
            let count = DocumentAutomation.replace(find, with: replacement, in: &document)
            guard count > 0 else { throw DocumentAutomation.Failure.notFound(find) }
            guard count == 1 || replacesAll else {
                throw Failure(
                    "The text appears \(count) times. Nothing was changed. Give more of the text around it, or set replace_all."
                )
            }
            return ["replaced": .int(count)]
        }
    }

    private static func rewrite(_ arguments: Arguments) throws -> CallTool.Result {
        let text = try required("text", in: arguments)
        let section = optional("section", in: arguments)
        guard section != nil || arguments["whole_document"]?.boolValue == true else {
            throw Failure("Name the section to rewrite, or set whole_document to replace everything.")
        }
        return try edit(arguments) { document in
            let words = try DocumentAutomation.wordCount(of: document, section: section)
            try DocumentAutomation.rewrite(text, in: &document, section: section)
            return ["words_replaced": .int(words)]
        }
    }

    private static func edit(
        _ arguments: Arguments, _ change: (inout WordDocument) throws -> Arguments
    ) throws -> CallTool.Result {
        let document = try document(arguments, isRequired: true)
        try document.checkIsFree()
        let old = content(of: document)
        var result = try document.automate(change)
        if document.content != old { result["has_unsaved_changes"] = .bool(true) }
        if document.content.trackRevisions {
            result["note"] = .string("This document tracks changes, but this edit was made directly and is not marked as one.")
        }
        return try json(result.merging(entry(for: document)) { edited, _ in edited })
    }

    // MARK: - Answering

    private static func text(_ string: String) -> ContentBlock { .text(string) }

    private static func encoded(_ object: Arguments) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(object), as: UTF8.self)
    }

    private static func json(_ object: Arguments) throws -> CallTool.Result {
        CallTool.Result(content: [text(try encoded(object))])
    }

    private static func required(_ name: String, in arguments: Arguments) throws -> String {
        guard let value = optional(name, in: arguments) else { throw Failure("\(name) is required.") }
        return value
    }

    private static func integer(_ name: String, in arguments: Arguments) throws -> Int? {
        switch arguments[name] {
        case nil, .null: return nil
        case .int(let value): return value
        case .double(let value):
            if let whole = Int(exactly: value) { return whole }
        default: break
        }
        throw Failure("\(name) has to be a whole number.")
    }

    private static func optional(_ name: String, in arguments: Arguments) -> String? {
        guard let value = arguments[name]?.stringValue, !value.isEmpty else { return nil }
        return value
    }
}
