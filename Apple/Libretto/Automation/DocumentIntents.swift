import AppIntents
import Foundation
import LibrettoEngine
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// Actions on a document file: each reads the file, saves any change straight
// back to it, and works on the document on screen when none is named.

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct GetDocumentTextIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.GetText.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.GetText.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Section", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Section.Read.Description", table: "Intents")
    )
    var section: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.GetText.Summary \(\.$document)", table: "Intents") {
            \.$section
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        let content = try DocumentLibrary.open(target).document
        var text: String
        if let section, !section.trimmingCharacters(in: .whitespaces).isEmpty {
            text = DocumentAutomation.text(of: content, blocks: try DocumentAutomation.section(named: section, in: content))
        } else {
            text = DocumentAutomation.text(of: content)
        }
        let clipped = DocumentLibrary.clipped(text)
        text = clipped.text
        if clipped.isClipped { text += "\n\n" + String(localized: "Intent.GetText.Clipped", table: "Intents") }
        return .result(value: text)
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct GetDocumentOutlineIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Outline.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Outline.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Outline.Summary \(\.$document)", table: "Intents")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        return .result(value: DocumentAutomation.outline(of: try DocumentLibrary.open(target).document))
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct FindInDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Find.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Find.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.SearchText", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.SearchText.Description", table: "Intents")
    )
    var query: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Find.Summary \(\.$query) \(\.$document)", table: "Intents")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        return .result(value: DocumentAutomation.find(query, in: try DocumentLibrary.open(target).document))
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct AddToDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Add.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Add.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Text", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Text.Description", table: "Intents"),
        inputOptions: String.IntentInputOptions(multiline: true)
    )
    var text: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Section", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Section.Add.Description", table: "Intents")
    )
    var section: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Add.Summary \(\.$text) \(\.$document)", table: "Intents") {
            \.$section
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        try DocumentLibrary.change(target) { try DocumentAutomation.append(text, to: &$0, inSection: section) }
        return .result(dialog: IntentDialog(LocalizedStringResource("Intent.Add.Done \(target.name)", table: "Intents")))
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct ReplaceInDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Replace.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Replace.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Find", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Find.Description", table: "Intents")
    )
    var find: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Replacement", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Replacement.Description", table: "Intents")
    )
    var replacement: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Replace.Summary \(\.$find) \(\.$replacement) \(\.$document)", table: "Intents")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        let count = DocumentAutomation.occurrences(of: find, in: try DocumentLibrary.open(target).document)
        guard count > 0 else { throw DocumentAutomation.Failure.notFound(find) }
        try await requestConfirmation(
            actionName: .set,
            dialog: IntentDialog(LocalizedStringResource(
                "Intent.Replace.Confirm \(count) \(find) \(replacement) \(target.name)", table: "Intents"))
        )
        let replaced = try DocumentLibrary.change(target) { DocumentAutomation.replace(find, with: replacement, in: &$0) }
        return .result(
            value: replaced,
            dialog: IntentDialog(LocalizedStringResource("Intent.Replace.Done \(replaced) \(target.name)", table: "Intents"))
        )
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct RewriteDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Rewrite.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Rewrite.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Text", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.NewText.Description", table: "Intents"),
        inputOptions: String.IntentInputOptions(multiline: true)
    )
    var text: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Section", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Section.Rewrite.Description", table: "Intents")
    )
    var section: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Rewrite.Summary \(\.$document) \(\.$text)", table: "Intents") {
            \.$section
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        let current = try DocumentLibrary.open(target).document
        let words = try DocumentAutomation.wordCount(of: current, section: section)
        let heading = section.flatMap { DocumentAutomation.heading(named: $0, in: current)?.text }
        let dialog = if let heading {
            IntentDialog(LocalizedStringResource("Intent.Rewrite.ConfirmSection \(words) \(heading) \(target.name)", table: "Intents"))
        } else {
            IntentDialog(LocalizedStringResource("Intent.Rewrite.Confirm \(words) \(target.name)", table: "Intents"))
        }
        try await requestConfirmation(actionName: .set, dialog: dialog)
        try DocumentLibrary.change(target) { try DocumentAutomation.rewrite(text, in: &$0, section: section) }
        return .result(dialog: IntentDialog(LocalizedStringResource("Intent.Rewrite.Done \(target.name)", table: "Intents")))
    }
}

@available(iOS 27.3, macOS 27.3, *)
enum NewDocumentFormat: String, AppEnum {
    case word
    case markdown
    case plainText

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Intent.Format.Type", table: "Intents"))
    }

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .word: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.Word", table: "Intents")),
        .markdown: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.Markdown", table: "Intents")),
        .plainText: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.PlainText", table: "Intents")),
    ]

    var format: DocumentFile.Format {
        switch self {
        case .word: return .word
        case .markdown: return .markdown
        case .plainText: return .plainText
        }
    }

    /// The document `markdown` makes in this format: formatted for Word, as it is written for text files.
    func document(from markdown: String) throws -> WordDocument {
        switch self {
        case .word:
            return markdown.isEmpty ? WordDocument() : MarkdownReader.document(from: markdown)
        case .markdown, .plainText:
            return try DocumentFile.read(Data(markdown.utf8), format: format)
        }
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct CreateDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Create.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Create.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Name", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Name.Description", table: "Intents")
    )
    var name: String

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Text", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Text.Description", table: "Intents"),
        inputOptions: String.IntentInputOptions(multiline: true)
    )
    var text: String?

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Format", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Format.Create.Description", table: "Intents"),
        default: .word
    )
    var format: NewDocumentFormat

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Create.Summary \(\.$format) \(\.$name)", table: "Intents") {
            \.$text
        }
    }

    #if os(macOS)
    /// A Mac app may write only where the person chooses, so the new document
    /// opens in a window of its own, to be saved where they like.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<DocumentEntity?> & ProvidesDialog {
        let content = try format.document(from: text ?? "")
        let type = format == .word ? UTType.openXMLDocument : format == .markdown ? .markdownDocument : .plainText
        let controller = NSDocumentController.shared
        guard let new = try controller.makeUntitledDocument(ofType: type.identifier) as? Document else {
            throw DocumentLibrary.Failure.unreachable(name)
        }
        new.start(with: content, named: name)
        controller.addDocument(new)
        new.makeWindowControllers()
        new.showWindows()
        NSApp.activate()
        return .result(value: nil, dialog: IntentDialog(LocalizedStringResource("Intent.Create.Opened \(name)", table: "Intents")))
    }
    #else
    func perform() async throws -> some IntentResult & ReturnsValue<DocumentEntity?> & ProvidesDialog {
        let entity = try DocumentLibrary.create(try format.document(from: text ?? ""), named: name, format: format.format)
        return .result(value: entity, dialog: IntentDialog(LocalizedStringResource("Intent.Create.Done \(entity.name)", table: "Intents")))
    }
    #endif
}

@available(iOS 27.3, macOS 27.3, *)
enum ExportFormat: String, AppEnum {
    case pdf
    case word
    case markdown
    case plainText

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Intent.Format.Type", table: "Intents"))
    }

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .pdf: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.PDF", table: "Intents")),
        .word: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.Word", table: "Intents")),
        .markdown: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.Markdown", table: "Intents")),
        .plainText: DisplayRepresentation(title: LocalizedStringResource("Intent.Kind.PlainText", table: "Intents")),
    ]
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct ExportDocumentIntent: AppIntent {
    static let title = LocalizedStringResource("Intent.Export.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Export.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var document: DocumentEntity?

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Format", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Format.Export.Description", table: "Intents"),
        default: .pdf
    )
    var format: ExportFormat

    static var parameterSummary: some ParameterSummary {
        Summary("Intent.Export.Summary \(\.$document) \(\.$format)", table: "Intents")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let target = try DocumentLibrary.target(document, else: $document.needsValueError(DocumentIntentText.which))
        let content = try DocumentLibrary.open(target).document
        let data: Data
        let type: UTType
        let fileExtension: String
        switch format {
        case .pdf:
            let reading = content.readingMarkdown
            data = await MainActor.run { PDFExporter.data(from: reading) }
            (type, fileExtension) = (.pdf, "pdf")
        case .word:
            let keepsMacros = content.hasMacros
            data = try DocumentFile.data(for: content, format: keepsMacros ? .macroEnabledWord : .word)
            (type, fileExtension) = keepsMacros ? (.macroEnabledDocument, "docm") : (.openXMLDocument, "docx")
        case .markdown:
            data = try DocumentFile.data(for: content, format: .markdown)
            (type, fileExtension) = (.markdownDocument, "md")
        case .plainText:
            data = try DocumentFile.data(for: content, format: .plainText)
            (type, fileExtension) = (.plainText, "txt")
        }
        return .result(value: IntentFile(data: data, filename: target.name + "." + fileExtension, type: type))
    }
}

@available(iOS 27.3, macOS 27.3, *)
@AppIntent(.tool)
struct OpenDocumentIntent: OpenIntent {
    static let title = LocalizedStringResource("Intent.Open.Title", table: "Intents")
    static let description = IntentDescription(LocalizedStringResource("Intent.Open.Description", table: "Intents"))
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: LocalizedStringResource("Intent.Parameter.Document", table: "Intents"),
        description: LocalizedStringResource("Intent.Parameter.Document.Description", table: "Intents")
    )
    var target: DocumentEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let url = target.url else { throw DocumentLibrary.Failure.unreachable(target.name) }
        try await DocumentOpener.open(url)
        return .result()
    }
}

@available(iOS 27.3, macOS 27.3, *)
enum DocumentIntentText {
    static var which: IntentDialog { IntentDialog(LocalizedStringResource("Intent.Document.Which", table: "Intents")) }
}

/// Opens a document file in Libretto, as picking it in the browser or the Finder would.
@MainActor
enum DocumentOpener {
    enum Failure: Error, LocalizedError {
        case unavailable

        var errorDescription: String? { String(localized: "Automation.Error.CannotOpen", table: "Intents") }
    }

    #if canImport(UIKit)
    /// The launch screen keeps the document controller a level below the one an open document has.
    private static func documentController(in controller: UIViewController?) -> UIDocumentViewController? {
        guard let controller else { return nil }
        if let found = controller as? UIDocumentViewController { return found }
        return controller.children.lazy.compactMap { documentController(in: $0) }.first
    }
    #endif

    static func open(_ url: URL) async throws {
        #if canImport(UIKit)
        // A document group opens whatever its browser reports picked, which is
        // how a file chosen in the browser reaches the editor; handing it the
        // file takes the same route, replacing any document already open.
        let documentController = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .compactMap { documentController(in: $0.rootViewController) }
            .first
        guard let browser = documentController?.launchOptions.browserViewController,
              let delegate = browser.delegate else { throw Failure.unavailable }
        delegate.documentBrowser?(browser, didPickDocumentsAt: [url])
        #else
        _ = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        #endif
    }
}
