import AppKit

/// The app: documents open in windows of their own, through `Document`.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let sourceCode = URL(string: "https://github.com/AtelierSuite/Libretto")!

    static func main() {
        let app = NSApplication.shared
        _ = DocumentController()
        let delegate = AppDelegate()
        app.delegate = delegate
        app.mainMenu = MainMenu.make()
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG && ATELIER_SCREENSHOTS && os(macOS)
        ScreenshotWindow.listen()
        #endif
        #if DEBUG && ATELIER_SCREENSHOTS
        ScreenshotMode.start()
        #else
        MCPServerManager.shared.startIfEnabled()
        #endif
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        #if DEBUG && ATELIER_SCREENSHOTS
        false
        #else
        true
        #endif
    }

    /// Launched, or brought back from the Dock, with nothing open: ask for a document
    /// to open rather than starting a blank one, as Pages and TextEdit do.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.showWindow(sender)
    }

    @objc func openSourceCode(_ sender: Any?) {
        NSWorkspace.shared.open(Self.sourceCode)
    }
}

/// The app's document controller, made first so it is the shared one.
final class DocumentController: NSDocumentController {
    /// Asked by AppKit however the app is quit, before it saves the documents marked as edited. One typed in a moment
    /// ago is not marked yet, and one AppKit isn't done with would hang.
    override var hasEditedDocuments: Bool {
        let documents = documents.compactMap { $0 as? Document }
        documents.forEach { $0.markLastChange() }
        repeat { documents.forEach { $0.waitUntilIdle() } } while documents.contains { $0.markLastChange() }
        return super.hasEditedDocuments
    }
}
