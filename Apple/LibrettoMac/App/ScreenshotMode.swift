#if DEBUG && ATELIER_SCREENSHOTS
import AppKit

@MainActor
enum ScreenshotMode {
    private static let windowSize = NSSize(width: 1440, height: 900)

    static func start() {
        NSApp.appearance = NSAppearance(named: .aqua)
        Task {
            let deadline = Date().addingTimeInterval(30)
            while controller?.window == nil && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            arrange()
        }
    }

    private static var controller: DocumentWindowController? {
        NSApp.windows.compactMap { $0.windowController as? DocumentWindowController }.first
    }

    private static func arrange() {
        guard let controller, let window = controller.window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(windowSize)
        if let screen = NSScreen.screens.first {
            window.setFrameOrigin(NSPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40))
        }
        guard let editor = controller.editor else { return }
        if UserDefaults.standard.string(forKey: "LibrettoScreenshotTab") == "review",
           let inspector = (window.contentViewController as? NSSplitViewController)?
            .splitViewItems.last?.viewController as? InspectorViewController {
            if let comment = editor.document.comments.first { editor.selectComment(comment.id) }
            inspector.showReview()
        } else {
            editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        editor.textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        editor.canvas.enclosingScrollView?.contentView.scroll(to: .zero)
    }

}
#endif
