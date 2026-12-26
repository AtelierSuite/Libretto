import AppKit
import Testing
@testable import LibrettoEngine
@testable import LibrettoMac

@MainActor
@Suite("Mac document windows")
struct DocumentWindowTests {
    @Test("Opening a Word file creates a visible page editor")
    func openWordFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("docx")
        var source = WordDocument()
        source.body = [.paragraph(Paragraph(text: "Window test"))]
        try DOCXWriter.data(from: source).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let (document, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        defer { document.close() }
        let controller = try #require(document.windowControllers.first as? DocumentWindowController)
        let window = try #require(controller.window)
        #expect(window.isVisible)
        let editor = try #require(controller.editor)
        #expect(editor.textView.window === window)
        #expect(editor.textView.string.contains("Window test"))
        #expect(window.title.contains(url.deletingPathExtension().lastPathComponent))
    }

    /// Opens a file and types in it, leaving the typing not yet handed over.
    private func typed(_ text: String, inNew fileExtension: String) async throws -> (Document, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + fileExtension)
        let format = try #require(DocumentFile.Format(filename: url.lastPathComponent))
        try DocumentFile.data(for: MarkdownReader.document(from: "Words"), format: format).write(to: url)
        let (opened, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        let document = try #require(opened as? Document)
        let editor = try #require(document.windowControllers.first?.window?.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        #expect(!DocumentAutomation.text(of: document.content).contains(text))
        return (document, url)
    }

    private func settle(until isDone: () throws -> Bool) async throws {
        for _ in 0..<200 where try !isDone() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try isDone())
    }

    private func text(in url: URL) throws -> String {
        let type = try #require(DocumentFile.Format(filename: url.lastPathComponent))
        return DocumentAutomation.text(of: try DocumentFile.read(Data(contentsOf: url), format: type))
    }

    @Test("Saving straight after the first typing saves it, and leaves it to undo", arguments: ["docx", "md"], [true, false])
    func savingTyping(fileExtension: String, isCommand: Bool) async throws {
        let (document, url) = try await typed("New ", inNew: fileExtension)
        defer {
            document.close()
            try? FileManager.default.removeItem(at: url)
        }
        // The second way is AppKit's own, which asks for the document with the save already under way.
        if isCommand { document.save(nil) } else { document.save(withDelegate: nil, didSave: nil, contextInfo: nil) }
        try await settle { try text(in: url) == "New Words" }
        try await settle { !document.isBeingSaved && document.undoManager?.canUndo == true }
        if isCommand { #expect(!document.isDocumentEdited) }
        document.undoManager?.undo()
        #expect(DocumentAutomation.text(of: document.content) == "Words")
        document.undoManager?.redo()
        #expect(DocumentAutomation.text(of: document.content) == "New Words")
        document.save(nil)
        try await settle { !document.isBeingSaved && !document.isDocumentEdited }
    }

    @Test("Printing straight after the first typing includes it")
    func printingTyping() async throws {
        let (document, url) = try await typed("New ", inNew: "docx")
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
            try? FileManager.default.removeItem(at: url)
        }
        var isDone = false
        document.performActivity(withSynchronousWaiting: false) { done in
            #expect((try? document.printOperation(withSettings: [:])) != nil)
            done()
            isDone = true
        }
        try await settle { isDone && document.undoManager?.canUndo == true }
        #expect(DocumentAutomation.text(of: document.content) == "New Words")
    }

    private final class Closer: NSObject {
        var answer: Bool?
        @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) { answer = shouldClose }
    }

    @Test("Closing straight after the first typing saves it, even while the app waits to quit", arguments: ["docx", "md"])
    func closingTyping(fileExtension: String) async throws {
        let (document, url) = try await typed("New ", inNew: fileExtension)
        defer {
            document.close()
            try? FileManager.default.removeItem(at: url)
        }
        let closer = Closer()
        document.canClose(
            withDelegate: closer, shouldClose: #selector(Closer.document(_:shouldClose:contextInfo:)), contextInfo: nil
        )
        // As quitting does: nothing here lets the main queue run.
        let end = Date.now.addingTimeInterval(5)
        while closer.answer == nil, Date.now < end {
            _ = NSApp.nextEvent(matching: [], until: Date.now.addingTimeInterval(0.02), inMode: .modalPanel, dequeue: false)
        }
        #expect(closer.answer == true)
        #expect(try text(in: url) == "New Words")
    }

    @Test("Typing is marked for AppKit to save when quitting, text being composed included", arguments: ["docx", "md"], [true, false])
    func markingTyping(fileExtension: String, isComposing: Bool) async throws {
        #expect(NSDocumentController.shared is DocumentController)
        let (document, url) = try await typed("New ", inNew: fileExtension)
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
            try? FileManager.default.removeItem(at: url)
        }
        if isComposing {
            let editor = try #require(document.windowControllers.first?.window?.firstResponder as? NSTextView)
            editor.setMarkedText(
                "にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 0, length: 0)
            )
        }
        #expect(!document.isDocumentEdited)
        #expect(document.markLastChange())
        #expect(!document.markLastChange())
        #expect(DocumentAutomation.text(of: document.content) == (isComposing ? "にほんNew Words" : "New Words"))
        try await settle { document.isDocumentEdited }
    }

    @Test("Mac table inspector restores cell text when an edit crosses a nested table boundary")
    func tableInspectorNestedTableRejection() async throws {
        let nested = Table(rows: [TableRow(cells: [TableCell(blocks: [.paragraph(Paragraph(text: "Inner"))])])], gridColumns: [2000], hasBorders: true)
        let outer = Table(rows: [TableRow(cells: [TableCell(blocks: [
            .paragraph(Paragraph(text: "Before")),
            .table(nested),
            .paragraph(Paragraph(text: "After")),
        ])])], gridColumns: [6000], hasBorders: true)
        var source = WordDocument()
        source.body = [.table(outer), .paragraph(Paragraph())]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("docx")
        try DOCXWriter.data(from: source).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let (opened, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        let document = try #require(opened as? Document)
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
        }
        let controller = try #require(document.windowControllers.first as? DocumentWindowController)
        let editor = try #require(controller.editor)
        let split = try #require(controller.window?.contentViewController as? NSSplitViewController)
        let inspector = try #require(split.splitViewItems.last?.viewController as? InspectorViewController)
        guard case .table(let openedTable) = document.content.body.first else {
            Issue.record("expected table")
            return
        }
        editor.state.selectedTableID = openedTable.id
        inspector.refresh()

        func editableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.stringValue == "Before\nInner\nAfter" { return field }
            for subview in view.subviews {
                if let found = editableField(in: subview) { return found }
            }
            return nil
        }

        let field = try #require(editableField(in: inspector.view))
        field.stringValue = "Collapsed"
        #expect(NSApp.sendAction(try #require(field.action), to: field.target, from: field))
        #expect(field.stringValue == "Before\nInner\nAfter")
        #expect(document.undoManager?.canUndo != true)
        #expect(editor.selectedTable?.rows[0].cells[0].plainText == "Before\nInner\nAfter")

        field.stringValue = "Start\nWithin\nEnd"
        #expect(NSApp.sendAction(try #require(field.action), to: field.target, from: field))
        #expect(editor.selectedTable?.rows[0].cells[0].plainText == "Start\nWithin\nEnd")
        #expect(editor.selectedTable?.rows[0].cells[0].blocks.contains { if case .table = $0 { true } else { false } } == true)
    }
}
