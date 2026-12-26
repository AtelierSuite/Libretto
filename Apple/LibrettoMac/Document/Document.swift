import AppKit
import LibrettoEngine
import PDFKit
import UniformTypeIdentifiers

/// A document window's document: a word-processing document, read from and
/// written to any of the files `DocumentFile` handles.
///
/// One converted from a format Libretto cannot write back, such as a Pages
/// '09 document, opens as a new document named after its file, so saving it
/// asks where to keep it as a Word document rather than writing over it.
final class Document: NSDocument {
    private(set) var content = WordDocument()
    /// The fonts the opened file's text is set in that are not installed,
    /// and what is drawn instead. Edits only pick installed fonts, so this
    /// is worked out once, as the file is read.
    private(set) var fontSubstitutions: [FontSubstitution] = []
    private let history = DocumentHistory()
    /// The name of the file a converted document came from.
    private var convertedName: String?
    /// What gave access to the file, when an assistant opened it.
    var access: ScopedAccess?
    private var savesUnderWay = 0
    /// Whether a save, or an autosave, has yet to finish.
    var isBeingSaved: Bool { savesUnderWay > 0 }
    /// Names the document to an assistant while it has no file to be known by.
    let unsavedID = "unsaved:" + UUID().uuidString
    /// Told when the document changes other than through the editor: an undo, a redo, a revert.
    var onReplace: ((WordDocument) -> Void)?
    /// Hands over what the editor holds that it has not yet, before the document is read for saving.
    var flushEditor: (() -> Void)?
    /// Whether AppKit has yet to mark the document as edited for its latest change, as it does a moment after.
    private var isChangeUnmarked = false
    private var isHandingOver = false
    /// Puts a change handed over to AppKit's own work on the undo stack.
    private var recordHandedOver: (() -> Void)?
    /// What a Markdown file being edited as rich text was made from, so it saves as that source until changed.
    var markdownKept: MarkdownEditing.Kept?

    /// Whether the file is Markdown, as its source or being edited as rich text.
    var isMarkdown: Bool {
        content.sourceLanguage == .markdown || content.sourceLanguage == nil && markdownKept != nil
    }

    override init() {
        super.init()
        let undoManager = DocumentUndoManager()
        undoManager.willStep = { [weak self] in self?.flushEditor?() }
        self.undoManager = undoManager
        attachHistory()
    }

    override class var autosavesInPlace: Bool { true }

    override func makeWindowControllers() {
        // A converted document opens as a new one, named after its file, before any window shows it.
        if !savesInPlace, let url = fileURL {
            convertedName = url.deletingPathExtension().lastPathComponent
            fileURL = nil
            fileType = UTType.openXMLDocument.identifier
        }
        addWindowController(DocumentWindowController(document: self))
    }

    private func attachHistory() {
        history.attach(to: undoManager, read: { [unowned self] in content }, write: { [unowned self] restored in
            content = restored
            onReplace?(restored)
        })
    }

    /// Fills a new, untitled document before its window opens, named as it will first be saved.
    func start(with content: WordDocument, named name: String) {
        self.content = content
        fontSubstitutions = Typography.fontSubstitutions(in: content)
        convertedName = name
        updateChangeCount(.changeDone)
    }

    /// Takes a change the editor made, for undo to put back.
    func apply(_ new: WordDocument, scope: EditScope) {
        recordHandedOver?()
        let old = content
        content = new
        guard !isHandingOver else {
            recordHandedOver = { [unowned self] in
                recordHandedOver = nil
                record(from: old, to: new, scope: scope)
            }
            DispatchQueue.main.async { [weak self] in self?.recordHandedOver?() }
            return
        }
        record(from: old, to: new, scope: scope)
    }

    private func record(from old: WordDocument, to new: WordDocument, scope: EditScope) {
        let isStep = history.record(from: old, to: new, scope: scope, canCoalesce: isDocumentEdited)
        // A keystroke that joins the step before it registers nothing of its own to mark the document edited.
        if !isStep, old != new, !isDocumentEdited { updateChangeCount(.changeDone) }
        isChangeUnmarked = old != new && !isDocumentEdited
    }

    override func updateChangeCount(_ change: NSDocument.ChangeType) {
        super.updateChangeCount(change)
        isChangeUnmarked = false
    }

    /// Marks a change AppKit doesn't know of yet, text still being composed included, so it doesn't close the
    /// document without saving. Whether there was one.
    @discardableResult
    func markLastChange() -> Bool {
        for case let textView as NSTextView in windowControllers.map(\.window?.firstResponder) where textView.hasMarkedText() {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        flushEditor?()
        guard isChangeUnmarked else { return false }
        updateChangeCount(.changeDone)
        return true
    }

    /// The document with what the editor still holds, for AppKit to save or print. An undo step made meanwhile
    /// would have AppKit wait for the work it is part of, and hang.
    private func handOver() -> WordDocument {
        isHandingOver = true
        defer { isHandingOver = false }
        flushEditor?()
        return content
    }

    /// Makes an assistant's change, all of it or none, as one step to undo.
    func automate<T>(_ change: (inout WordDocument) throws -> T) throws -> T {
        try checkIsFree()
        flushEditor?()
        let old = content
        var new = old
        let value = try change(&new)
        guard new != old else { return value }
        guard old.permits(new, edit: .typing) else {
            throw MCPTools.Failure("The document is protected against this change.")
        }
        if savesPages, PagesWriter.hasUnsavableChanges(new), !PagesWriter.hasUnsavableChanges(old) {
            throw MCPTools.Failure("A Pages file can't keep this change. The person can save the document as Word first.")
        }
        apply(new, scope: .other)
        onReplace?(new)
        return value
    }

    /// Refuses an assistant's change to a locked document, or while the person is in the middle of something in it.
    func checkIsFree() throws {
        // `isLocked` is as it was when the file was opened.
        let isFileLocked = fileAttributes?[.immutable] as? Bool ?? false
        guard !isInViewingMode, !isBrowsingVersions, !isLocked, !isFileLocked else {
            throw MCPTools.Failure("The document is locked, or an earlier version is being looked at, so it can’t be changed.")
        }
        try MCPTools.checkIsFree(windowControllers.compactMap(\.window))
    }

    /// Whether the file isn't as the document last read or saved it.
    var isFileChangedElsewhere: Bool {
        guard let known = fileModificationDate, let date = fileAttributes?[.modificationDate] as? Date else { return false }
        return abs(date.timeIntervalSince(known)) > 0.001
    }

    /// Those of the file itself, when it was opened through a link.
    private var fileAttributes: [FileAttributeKey: Any]? {
        guard let fileURL else { return nil }
        return try? FileManager.default.attributesOfItem(atPath: (MCPPath.resolve(fileURL) ?? fileURL).path)
    }

    // MARK: - Reading

    // Documents are read and written on the main thread: neither is done concurrently.

    override func read(from fileWrapper: FileWrapper, ofType typeName: String) throws {
        let type = UTType(typeName) ?? .openXMLDocument
        let read = try DocumentFile.read(fileWrapper, contentType: type)
        MainActor.assumeIsolated {
            recordHandedOver = nil
            content = read
            markdownKept = nil
            fontSubstitutions = Typography.fontSubstitutions(in: read)
            undoManager?.removeAllActions()
            onReplace?(read)
        }
    }

    /// Whether the document is saved back into the file it came from: not
    /// one converted from a format Libretto only reads.
    var savesInPlace: Bool { content.importedFormat == nil || savesPages }

    /// Whether it is a Pages document its edits are saved back into.
    var savesPages: Bool { content.pagesSource?.body != nil }

    override var displayName: String! {
        get { fileURL == nil ? convertedName ?? super.displayName : super.displayName }
        set { super.displayName = newValue }
    }

    // MARK: - Writing

    /// Closing gives up access to the file, but a save under way keeps it until it is done.
    override func close() {
        super.close()
        access = nil
    }

    /// Does what makes AppKit wait on the main thread once AppKit is done with the document. After the first change
    /// it checks the file for a moment, and waiting for that on the main thread, which it needs, would hang.
    private func whenIdle(_ work: @escaping @MainActor () -> Void) {
        flushEditor?()
        performActivity(withSynchronousWaiting: false) { done in
            done()
            // Not through the main queue, which is stopped while the app waits to quit.
            MainActor.assumeIsolated(work)
        }
    }

    /// Lets AppKit finish with the document, unless that takes an answer to a sheet.
    func waitUntilIdle() {
        var isIdle = false
        performActivity(withSynchronousWaiting: false) { done in
            done()
            MainActor.assumeIsolated { isIdle = true }
        }
        while !isIdle, windowForSheet?.attachedSheet == nil {
            RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.02))
        }
    }

    override func save(_ sender: Any?) { whenIdle { super.save(sender) } }
    override func saveAs(_ sender: Any?) { whenIdle { super.saveAs(sender) } }
    override func duplicate(_ sender: Any?) { whenIdle { super.duplicate(sender) } }
    override func rename(_ sender: Any?) { whenIdle { super.rename(sender) } }
    override func move(_ sender: Any?) { whenIdle { super.move(sender) } }
    override func revertToSaved(_ sender: Any?) { whenIdle { super.revertToSaved(sender) } }
    override func printDocument(_ sender: Any?) { whenIdle { super.printDocument(sender) } }

    override func canClose(
        withDelegate delegate: Any, shouldClose selector: Selector?, contextInfo: UnsafeMutableRawPointer?
    ) {
        markLastChange()
        nonisolated(unsafe) let (delegate, contextInfo) = (delegate, contextInfo)
        whenIdle { super.canClose(withDelegate: delegate, shouldClose: selector, contextInfo: contextInfo) }
    }

    override func save(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        savesUnderWay += 1
        super.save(to: url, ofType: typeName, for: saveOperation) { [access] error in
            self.savesUnderWay -= 1
            withExtendedLifetime(access) { completionHandler(error) }
        }
    }

    override func fileWrapper(ofType typeName: String) throws -> FileWrapper {
        let type = UTType(typeName) ?? .openXMLDocument
        let content = MainActor.assumeIsolated {
            let content = handOver()
            // Markdown being edited as rich text is saved as its source.
            if content.sourceLanguage == nil, type.conforms(to: .markdownDocument) {
                return MarkdownEditing.source(from: content, kept: markdownKept)
            }
            return content
        }
        return try DocumentFile.fileWrapper(for: content, contentType: type)
    }

    /// Pages only where there is a Pages document to write the edits back into.
    override func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] {
        let pages = [UTType.pagesDocument.identifier, UTType.pagesPackage.identifier]
        let savesPages = MainActor.assumeIsolated { self.savesPages }
        return super.writableTypes(for: saveOperation).filter { savesPages || !pages.contains($0) }
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        savePanel.isExtensionHidden = false
        return true
    }

    /// Saves a copy as a Word document, for what a Pages document cannot keep.
    @objc func saveAsWordDocument(_ sender: Any?) {
        flushEditor?()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [content.hasMacros ? .macroEnabledDocument : .openXMLDocument]
        panel.nameFieldStringValue = displayName ?? String(localized: "Document.DefaultName")
        guard let window = windowControllers.first?.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let type = (panel.allowedContentTypes.first ?? .openXMLDocument).identifier
            save(to: url, ofType: type, for: .saveToOperation) { error in
                if let error { self.presentError(error) }
            }
        }
    }

    // MARK: - PDF and printing

    @objc func exportPDF(_ sender: Any?) {
        flushEditor?()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = (displayName ?? String(localized: "Document.DefaultName")) + ".pdf"
        guard let window = windowControllers.first?.window else { return }
        let document = content.readingMarkdown
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try PDFExporter.data(from: document).write(to: url, options: .atomic)
            } catch {
                self?.presentError(error)
            }
        }
    }

    override func printOperation(withSettings printSettings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation {
        guard let pdf = PDFDocument(data: PDFExporter.data(from: handOver().readingMarkdown)),
              let operation = pdf.printOperation(for: printInfo, scalingMode: .pageScaleDownToFit, autoRotate: true)
        else { throw CocoaError(.fileWriteUnknown) }
        operation.jobTitle = displayName
        return operation
    }
}

/// Has the editor hand over typing it still holds before a step is undone or redone.
private final class DocumentUndoManager: UndoManager {
    var willStep: (() -> Void)?

    override func undo() {
        willStep?()
        super.undo()
    }

    override func redo() {
        willStep?()
        super.redo()
    }
}
