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
}
