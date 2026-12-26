import AppKit
import LibrettoEngine
import WebKit

/// A Markdown file as it reads, drawn by WebKit with scripts off, so HTML in
/// the file can show but not run. Links open in the browser.
@MainActor
final class MarkdownPreview: NSObject, WKNavigationDelegate {
    let view: NSView = Paper()
    let webView: WKWebView
    private var shownText: String?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("markdownPreview")
        webView.autoresizingMask = [.width, .height]
        view.addSubview(webView)
    }

    func show(_ text: String, title: String) {
        guard text != shownText else { return }
        shownText = text
        webView.loadHTMLString(MarkdownHTML.page(from: text, title: title), baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
        if url.fragment != nil, url.scheme == "about" { return .allow }
        NSWorkspace.shared.open(url)
        return .cancel
    }

    /// Behind the page, which draws no background, in the page's own appearance.
    private final class Paper: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }
}
