import LibrettoEngine
import SwiftUI
import WebKit

/// How a Markdown file is being worked on.
enum MarkdownMode: String, CaseIterable, Identifiable {
    case source
    case preview
    case richText

    var id: String { rawValue }

    var label: String {
        switch self {
        case .source: return String(localized: "Markdown.Mode.Source")
        case .preview: return String(localized: "Markdown.Mode.Preview")
        case .richText: return String(localized: "Markdown.Mode.RichText")
        }
    }

    var symbolName: String {
        switch self {
        case .source: return "chevron.left.forwardslash.chevron.right"
        case .preview: return "eye"
        case .richText: return "textformat"
        }
    }
}

/// A Markdown file as it reads, drawn by WebKit with scripts off, so HTML in
/// the file can show but not run. Links open in the browser.
struct MarkdownPreviewView: UIViewRepresentable {
    var text: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.dataDetectorTypes = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "markdownPreview"
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.shownText != text else { return }
        context.coordinator.shownText = text
        view.loadHTMLString(MarkdownHTML.page(from: text), baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var shownText: String?

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            if url.fragment != nil, url.scheme == "about" { return .allow }
            await UIApplication.shared.open(url)
            return .cancel
        }
    }
}
