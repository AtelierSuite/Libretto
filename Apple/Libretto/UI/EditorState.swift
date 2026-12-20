import LibrettoEngine
import SwiftUI

/// A modal panel presented over the document, as a sheet.
enum EditorPanel: String, Identifiable, Hashable {
    case format
    case paragraph
    case pageSetup
    case table
    case insertTable
    case link
    case headerFooter
    case comments
    case review
    case notes
    case navigator
    case crossReference
    case symbols
    case picture
    case equation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .format: return String(localized: "Panel.Format.Title")
        case .paragraph: return String(localized: "Panel.Paragraph.Title")
        case .pageSetup: return String(localized: "Panel.PageSetup.Title")
        case .table: return String(localized: "Panel.Table.Title")
        case .insertTable: return String(localized: "Panel.InsertTable.Title")
        case .link: return String(localized: "Panel.Link.Title")
        case .headerFooter: return String(localized: "Panel.HeaderFooter.Title")
        case .comments: return String(localized: "Panel.Comments.Title")
        case .review: return String(localized: "Panel.Review.Title")
        case .notes: return String(localized: "Panel.Notes.Title")
        case .navigator: return String(localized: "Panel.Navigator.Title")
        case .crossReference: return String(localized: "Panel.CrossReference.Title")
        case .symbols: return String(localized: "Panel.Symbols.Title")
        case .picture: return String(localized: "Panel.Picture.Title")
        case .equation: return String(localized: "Panel.Equation.Title")
        }
    }
}

/// How the document is shown.
enum ViewMode: String, CaseIterable, Identifiable {
    /// Pages at the document's own page size, editable.
    case page
    /// Reflowed to the width of the screen, for reading.
    case mobile

    var id: String { rawValue }

    var label: String {
        switch self {
        case .page: return String(localized: "ViewMode.Page")
        case .mobile: return String(localized: "ViewMode.Mobile")
        }
    }

    var symbolName: String {
        switch self {
        case .page: return "doc.text"
        case .mobile: return "iphone"
        }
    }
}

/// What kind of change an edit was, so a run of the same kind undoes as one.
enum EditScope: Equatable {
    case typing
    case formatting
    case paragraphStyle
    case list
    case insertion
    case table
    case pageSetup
    case headerFooter
    case comment
    case form(String, String), stopProtection
    case review
    case notes
    case other

    /// Typing, and editing a table's text or a header, arrive a keystroke at a time.
    var coalesces: Bool { self == .typing || self == .table || self == .headerFooter || self == .notes }

    var protectedEdit: WordDocument.ProtectedEdit {
        switch self {
        case .typing: return .typing
        case .table: return .table
        case .form(let id, let value): return .form(id, value)
        case .stopProtection: return .stop
        case .comment: return .comment
        default: return .other
        }
    }

    var actionName: String {
        switch self {
        case .typing: return String(localized: "Undo.Typing")
        case .formatting: return String(localized: "Undo.Formatting")
        case .paragraphStyle: return String(localized: "Undo.ParagraphStyle")
        case .list: return String(localized: "Undo.List")
        case .insertion: return String(localized: "Undo.Insertion")
        case .table: return String(localized: "Undo.Table")
        case .pageSetup: return String(localized: "Undo.PageSetup")
        case .headerFooter: return String(localized: "Undo.HeaderFooter")
        case .comment: return String(localized: "Undo.Comment")
        case .form, .stopProtection, .review: return String(localized: "Undo.Review")
        case .notes: return String(localized: "Undo.Notes")
        case .other: return String(localized: "Undo.Edit")
        }
    }
}

/// How the text at the selection is formatted, for lighting up controls.
struct SelectionFormat: Equatable {
    var isBold = false
    var isItalic = false
    var isUnderlined = false
    var isStruckThrough = false
    var verticalAlignment: RunStyle.VerticalPosition = .baseline
    /// Half-points.
    var fontSize = 22
    /// The font the text resolves to, a theme font as `+minor` or `+major`.
    var fontName: String?
    /// `w:u`'s kind: `none` when not underlined, `single`, `double` and the rest.
    var underlineKind = "none"
    var isDoubleStruckThrough = false
    var smallCaps = false
    var allCaps = false
    var outline = false
    var shadow = false
    var emboss = false
    var imprint = false
    var isHidden = false
    /// Twentieths of a point.
    var characterSpacing = 0
    /// Half-points.
    var position = 0
    var colorHex: String?
    var highlight: String?
    var alignment: ParagraphAlignment = .leading
    var styleChoice: ParagraphStyleChoice?
    var listKind: ListKind?
    /// Twentieths of a point.
    var spacingBefore = 0
    var spacingAfter = 0
    var lineSpacing: Double = 1
    var keepNext = false
    var keepLines = false
    var widowControl = false
    var pageBreakBefore = false
    var shadingHex: String?
    var borders: ParagraphBorders?
    var tabStops: [TabStop] = []
    var dropCap: DropCap?
}

/// Everything about the editing session that isn't part of the document itself.
@MainActor
@Observable
final class EditorState {
    var viewMode: ViewMode = .page
    /// The file's name, for fields that show it.
    var fileName: String?
    var showsHiddenText = false
    var presentedPanel: EditorPanel? {
        didSet {
            // Panels edit the document directly, so it must be up to date first.
            if presentedPanel != nil { controller?.flush() }
        }
    }
    var selectionFormat = SelectionFormat()
    /// The table the selection is on, if any, which the table panel edits.
    var selectedTableID: Table.ID?
    /// Whether the selection is in a link, which the link panel edits.
    var isOnLink = false
    /// Whether the selection is on a picture, which the picture panel edits.
    var isOnImage = false
    /// Whether the selection is on an equation, which the equation panel edits.
    var isOnEquation = false
    /// Whether the selection is on a tracked change, and whether changes are being tracked.
    var isOnChange = false
    var isTracking = false
    /// The comments on the text at the selection.
    var selectedCommentIDs: [String] = []
    /// The comment the comments panel opens to.
    var focusedCommentID: String?
    /// The note the notes panel opens to, by `kind:id`.
    var focusedNoteKey: String?
    /// What the navigation panel shows.
    var navigatorTab: NavigatorPanel.Tab = .headings
    /// What the last change was, read by the history when it records it.
    var pendingScope: EditScope = .other
    var errorMessage: String?
    var isShowingUnsupportedFeatureNotice = false
    var isPickingPhoto = false
    /// Find was asked for from the reader, which has no find bar: the page
    /// view opens one once it is on screen.
    @ObservationIgnored var wantsFind = false
    /// Whether the find bar is open, which the floating bar keeps out of the way of.
    var isFinding = false
    /// Whether the code editor is asking for a line to go to.
    var isGoingToLine = false
    /// The page view zooms out to fit; this is how far, for the zoom readout.
    var zoom: CGFloat = 1

    /// The page view's editor, while it is on screen.
    @ObservationIgnored weak var controller: DocumentTextController?
    /// The code editor, while a source file is open.
    @ObservationIgnored weak var codeEditor: CodeEditorController?
    /// What the code editor indents lines with: what the file's lines are
    /// indented with once it opens, until another is chosen.
    var codeIndentUnit: IndentUnit?
}

/// A string catalog key built at run time. `LocalizedStringKey("Name.\(value)")` would look up
/// `Name.%@` instead, as interpolating into a key makes a format of it.
func localizedKey(_ key: String) -> LocalizedStringKey {
    LocalizedStringKey(key)
}
