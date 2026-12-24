import AppKit
import LibrettoEngine
import Testing
import WebKit
@testable import LibrettoMac

@MainActor
@Suite("Settings", .serialized)
struct SettingsTests {
    private func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// The colour a view draws at a point of its own.
    private func colour(of view: NSView, at point: CGPoint) throws -> NSColor {
        let rect = CGRect(origin: point, size: CGSize(width: 1, height: 1))
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: image)
        return try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
    }

    private func resolved(_ value: Any?, in view: NSView) throws -> NSColor {
        let colour = try #require(value as? NSColor)
        var result: NSColor?
        view.effectiveAppearance.performAsCurrentDrawingAppearance { result = colour.usingColorSpace(.sRGB) }
        return try #require(result)
    }

    /// The colour WebKit gives the page's text, once it has loaded and taken on the appearance.
    private func textColour(of web: WKWebView, isLight: Bool) async throws -> NSColor {
        var colour = NSColor.clear
        for _ in 0..<100 {
            let css = try? await web.evaluateJavaScript("document.querySelector('p') && getComputedStyle(document.querySelector('p')).color")
            let parts = (css as? String ?? "").split { !$0.isNumber }.compactMap { Double($0) }
            if parts.count >= 3 {
                colour = NSColor(srgbRed: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: 1)
                if (luminance(colour) > 0.5) == isLight { return colour }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return colour
    }

    private func luminance(_ colour: NSColor) -> Double {
        0.2126 * colour.redComponent + 0.7152 * colour.greenComponent + 0.0722 * colour.blueComponent
    }

    /// Roughly the ratio accessibility guidelines give.
    private func contrast(_ first: NSColor, _ second: NSColor) -> Double {
        let (one, other) = (pow(luminance(first), 2.2) + 0.05, pow(luminance(second), 2.2) + 0.05)
        return max(one, other) / min(one, other)
    }

    @Test("Turning Show in Dark Mode off lights open documents and nothing else", arguments: ["docx", "swift", "md"])
    func darkMode(fileExtension: String) async throws {
        let saved = UserDefaults.standard.object(forKey: DocumentAppearance.key)
        let appearance = NSApp.appearance
        UserDefaults.standard.removeObject(forKey: DocumentAppearance.key)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + fileExtension)
        defer {
            NSApp.appearance = appearance
            UserDefaults.standard.set(saved, forKey: DocumentAppearance.key)
            try? FileManager.default.removeItem(at: url)
        }
        let source = MarkdownReader.document(from: "let words = 1")
        let format = try #require(DocumentFile.Format(filename: url.lastPathComponent))
        try DocumentFile.data(for: source, format: format).write(to: url)
        let (document, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        defer { document.close() }
        let controller = try #require(document.windowControllers.first as? DocumentWindowController)
        let content = try #require(controller.window?.contentView)
        if fileExtension == "md" { controller.showMarkdownPreview(nil) }

        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let canvas: NSView = try fileExtension == "md" ? #require(find(WKWebView.self, in: content)?.superview)
            : #require(controller.editor?.canvas.enclosingScrollView ?? find(CodeTextView.self, in: content)?.enclosingScrollView)
        let web = find(WKWebView.self, in: content)

        #expect(DocumentAppearance.showsDarkMode)
        func check(isDark expected: Bool) async throws {
            #expect(isDark(canvas) == expected)
            #expect(isDark(content))
            let (paper, ink): (NSColor, NSColor)
            if let web {
                paper = try colour(of: canvas, at: CGPoint(x: 3, y: 3))
                ink = try await textColour(of: web, isLight: expected)
            } else if let editor = controller.editor {
                // Inside the page, in the margin above its text.
                let text = editor.textView
                paper = try colour(of: editor.canvas, at: CGPoint(x: text.frame.midX, y: text.frame.minY - 20))
                ink = try resolved(text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil), in: canvas)
                #expect(editor.scheme == (expected ? .dark : .light))
            } else {
                let text = try #require(find(CodeTextView.self, in: canvas))
                paper = try colour(of: text, at: CGPoint(x: text.bounds.maxX - 3, y: text.visibleRect.maxY - 3))
                ink = try resolved(text.textStorage?.attribute(.foregroundColor, at: 6, effectiveRange: nil), in: canvas)
                let keyword = try resolved(text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil), in: canvas)
                #expect(keyword != ink)
                keywords.append(keyword)
                #expect(contrast(keyword, paper) > 2.5)
            }
            #expect((luminance(paper) < 0.2) == expected, "\(paper)")
            #expect((luminance(paper) > 0.8) == !expected, "\(paper)")
            #expect(contrast(ink, paper) > 4.5, "\(ink) on \(paper)")
        }
        var keywords: [NSColor] = []
        try await check(isDark: true)
        DocumentAppearance.showsDarkMode = false
        try await check(isDark: false)
        DocumentAppearance.showsDarkMode = true
        try await check(isDark: true)
        if fileExtension == "swift" { #expect(keywords.count == 3 && keywords[0] != keywords[1] && keywords[0] == keywords[2]) }
    }
}
