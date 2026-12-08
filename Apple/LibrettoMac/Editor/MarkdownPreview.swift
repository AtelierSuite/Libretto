import AppKit
import LibrettoEngine
import WebKit

/// A Markdown file as it reads, drawn by WebKit with scripts off, so HTML in
/// the file can show but not run. Links open in the browser.
@MainActor
final class MarkdownPreview: NSObject, WKNavigationDelegate {
    let view: WKWebView
    private var shownText: String?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.setAccessibilityIdentifier("markdownPreview")
    }

    func show(_ text: String, title: String) {
        guard text != shownText else { return }
        shownText = text
        view.loadHTMLString(MarkdownHTML.page(from: text, title: title), baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
        NSWorkspace.shared.open(url)
        return .cancel
    }
}
