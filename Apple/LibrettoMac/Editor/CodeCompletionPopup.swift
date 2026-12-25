import AppKit
import LibrettoEngine
import SwiftUI

/// The completions for the word being typed, on glass under it, each in the
/// editor's font and coloured as the code would be.
@MainActor
final class CodeCompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onAccept: ((CodeCompletion) -> Void)?

    private(set) var completions: [CodeCompletion] = []
    private let panel: NSPanel
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var language = SourceLanguage.plainText
    private var scheme = ColorScheme.light
    private static let maxRows = 8
    private static let inset: CGFloat = 6

    var isVisible: Bool { panel.isVisible }
    var selectedIndex: Int? { completions.indices.contains(table.selectedRow) ? table.selectedRow : nil }

    override init() {
        panel = PopupPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hidesOnDeactivate = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("completion"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .regular
        table.focusRingType = .none
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: Self.inset, left: 0, bottom: Self.inset, right: 0)

        let glass = NSGlassEffectView()
        glass.cornerRadius = 12
        glass.contentView = scroll
        panel.contentView = glass
    }

    /// Shows `completions` under `anchor`, a rect in screen coordinates, with the first chosen or none.
    func show(
        _ completions: [CodeCompletion], under anchor: NSRect, in parent: NSWindow,
        font: NSFont, language: SourceLanguage, scheme: ColorScheme, selectingFirst: Bool
    ) {
        guard !completions.isEmpty else { return hide() }
        let previous = selectedIndex.map { self.completions[$0] }
        self.completions = completions
        self.font = font
        self.language = language
        self.scheme = scheme
        panel.appearance = DocumentAppearance.canvas
        table.reloadData()
        let rowHeight = ceil(font.ascender - font.descender + font.leading) + 8
        table.rowHeight = rowHeight

        let widest = completions.map { text(for: $0).size().width }.max() ?? 0
        let width = min(max(widest + 52, 180), 520)
        let height = rowHeight * CGFloat(min(completions.count, Self.maxRows)) + Self.inset * 2
        let screen = parent.screen?.visibleFrame ?? .infinite
        var origin = NSPoint(x: anchor.minX - 36, y: anchor.minY - height - 4)
        if origin.y < screen.minY { origin.y = anchor.maxY + 4 }
        origin.x = min(max(origin.x, screen.minX), screen.maxX - width)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        table.tableColumns.first?.width = width

        if let previous, let index = completions.firstIndex(of: previous) {
            select(index)
        } else if selectingFirst {
            select(0)
        } else {
            table.deselectAll(nil)
            table.scrollRowToVisible(0)
        }
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        completions = []
        table.reloadData()
    }

    /// Moves the choice by `offset` rows, from none to the first going down.
    func move(by offset: Int) {
        guard !completions.isEmpty else { return }
        let row = selectedIndex.map { $0 + offset } ?? (offset > 0 ? 0 : completions.count - 1)
        select(min(max(row, 0), completions.count - 1))
    }

    private func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0, table.clickedRow < completions.count else { return }
        onAccept?(completions[table.clickedRow])
    }

    /// A snippet shows the code it puts in; a keyword or word, itself.
    private func text(for completion: CodeCompletion) -> NSAttributedString {
        let shown = completion.kind == .snippet ? completion.preview : completion.label
        let text = NSMutableAttributedString(string: shown, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        SyntaxHighlighter.apply(language, to: text, scheme: scheme, plainColor: .labelColor)
        return text
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { completions.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CompletionRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: CompletionCell.identifier, owner: nil) as? CompletionCell ?? CompletionCell()
        let completion = completions[row]
        cell.configure(text: text(for: completion), isSnippet: completion.kind == .snippet, font: font)
        return cell
    }
}

private final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The chosen row, lightly filled, so the code's colours still read on it.
private final class CompletionRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 6, yRadius: 6).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }
}

private final class CompletionCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("CompletionCell")
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        addSubview(icon)
        addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func configure(text: NSAttributedString, isSnippet: Bool, font: NSFont) {
        label.attributedStringValue = text
        icon.image = isSnippet ? NSImage(systemSymbolName: "curlybraces", accessibilityDescription: nil) : nil
        icon.symbolConfiguration = .init(pointSize: font.pointSize * 0.8, weight: .regular)
        setAccessibilityLabel(text.string)
    }
}
