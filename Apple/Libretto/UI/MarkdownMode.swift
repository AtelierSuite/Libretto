import Foundation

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
