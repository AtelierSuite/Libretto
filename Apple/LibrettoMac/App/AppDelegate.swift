import AppKit

/// The app: documents open in windows of their own, through `Document`.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var documentsToSave: [Document] = []

    static let sourceCode = URL(string: "https://github.com/AtelierSuite/Libretto")!

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.mainMenu = MainMenu.make()
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        ScreenshotMode.start()
        #endif
        MCPServerManager.shared.startIfEnabled()
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { true }

    /// Launched, or brought back from the Dock, with nothing open: ask for a document
    /// to open rather than starting a blank one, as Pages and TextEdit do.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    /// AppKit asks about documents already marked as edited, which ones typed in a moment ago are not yet.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        documentsToSave = NSDocumentController.shared.documents.compactMap { $0 as? Document }.filter { $0.hasUnmarkedChange }
        guard !documentsToSave.isEmpty else { return .terminateNow }
        RunLoop.main.perform(inModes: [.common, .modalPanel]) { MainActor.assumeIsolated { self.saveNext() } }
        return .terminateLater
    }

    private func saveNext() {
        guard let document = documentsToSave.popLast() else { return NSApp.reply(toApplicationShouldTerminate: true) }
        document.canClose(
            withDelegate: self, shouldClose: #selector(document(_:shouldClose:contextInfo:)), contextInfo: nil
        )
    }

    @objc private func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        if shouldClose { saveNext() } else { NSApp.reply(toApplicationShouldTerminate: false) }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.showWindow(sender)
    }

    @objc func openSourceCode(_ sender: Any?) {
        NSWorkspace.shared.open(Self.sourceCode)
    }
}
