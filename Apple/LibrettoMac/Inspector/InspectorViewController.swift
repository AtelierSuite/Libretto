import AppKit
import UniformTypeIdentifiers
import LibrettoEngine

/// The sidebar beside the pages: formatting for the selection, the page
/// setup of its section, and tracked changes and comments.
@MainActor
final class InspectorViewController: NSViewController {
    private let state: EditorState
    weak var editor: PageEditor? {
        didSet { refresh() }
    }

    private let tabs = NSSegmentedControl()
    private let format = FormatInspector()
    private let page = PageInspector()
    private let review = ReviewInspector()
    private let scrollView = NSScrollView()

    init(state: EditorState) {
        self.state = state
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func loadView() {
        let root = NSView()
        tabs.segmentStyle = .automatic
        tabs.segmentCount = 3
        for (index, key) in ["ActionBar.Format", "ActionBar.PageSetup", "Panel.Review.Title"].enumerated() {
            tabs.setLabel(String(localized: String.LocalizationValue(key)), forSegment: index)
        }
        tabs.selectedSegment = 0
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.setAccessibilityIdentifier("inspectorTabs")

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tabs)
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            tabs.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            tabs.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 12),
            scrollView.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        for pane in [format, page, review] as [InspectorPane] { pane.inspector = self }
        view = root
        show(format)
    }

    @objc private func tabChanged() {
        let panes: [InspectorPane] = [format, page, review]
        show(panes[max(0, tabs.selectedSegment)])
    }

    private func show(_ pane: InspectorPane) {
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        pane.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(pane)
        scrollView.documentView = document
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            pane.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 14),
            pane.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -14),
            pane.topAnchor.constraint(equalTo: document.topAnchor),
            pane.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -14),
        ])
        refresh()
    }

    /// Shows the selection's formatting, and the document's changes and comments, as they are now.
    func refresh() {
        guard isViewLoaded else { return }
        let panes: [InspectorPane] = [format, page, review]
        for pane in panes where pane.superview != nil {
            pane.refresh(editor: editor, state: state)
        }
    }

    /// Opens the review tab, for the comments.
    func showReview() {
        tabs.selectedSegment = 2
        tabChanged()
    }

    #if DEBUG && ATELIER_SCREENSHOTS
    func showPageSetup() {
        tabs.selectedSegment = 1
        tabChanged()
    }
    #endif

    var windowController: DocumentWindowController? { view.window?.windowController as? DocumentWindowController }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Building blocks

/// One of the inspector's tabs: a column of sections.
@MainActor
class InspectorPane: NSStackView {
    weak var inspector: InspectorViewController?
    var editor: PageEditor? { inspector?.editor }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func refresh(editor: PageEditor?, state: EditorState) {}

    func header(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    func addSection(_ title: String, _ views: [NSView]) {
        if !arrangedSubviews.isEmpty {
            let line = NSBox()
            line.boxType = .separator
            addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            setCustomSpacing(12, after: line)
        }
        addArrangedSubview(header(title))
        for view in views {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        if let last = views.last { setCustomSpacing(14, after: last) }
    }

    /// A row of a label and a control at its end. Controls that fill take the same share of every row,
    /// so they line up down the pane; the rest keep their own size.
    func row(_ title: String, _ control: NSView, fills: Bool = true) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView()
        row.addView(label, in: .leading)
        row.addView(control, in: .trailing)
        if fills { control.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.62).isActive = true }
        return row
    }

    func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .push
        button.controlSize = .regular
        return button
    }

    func buttons(_ buttons: [NSButton]) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.distribution = .fillEqually
        return row
    }
}

/// A number of points, typed or stepped.
final class PointsField: NSStackView {
    let field = NSTextField()
    let stepper = NSStepper()
    var onChange: ((Double) -> Void)?

    init(range: ClosedRange<Double>, step: Double) {
        super.init(frame: .zero)
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 1
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        field.formatter = formatter
        field.alignment = .right
        field.target = self
        field.action = #selector(typed)
        field.widthAnchor.constraint(equalToConstant: 56).isActive = true
        stepper.minValue = range.lowerBound
        stepper.maxValue = range.upperBound
        stepper.increment = step
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(stepped)
        let unit = NSTextField(labelWithString: String(localized: "Mac.Unit.Points"))
        unit.textColor = .secondaryLabelColor
        setViews([field, stepper, unit], in: .trailing)
        spacing = 4
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var value: Double {
        get { stepper.doubleValue }
        set {
            stepper.doubleValue = newValue
            field.doubleValue = newValue
        }
    }

    @objc private func typed() {
        stepper.doubleValue = field.doubleValue
        onChange?(stepper.doubleValue)
    }

    @objc private func stepped() {
        field.doubleValue = stepper.doubleValue
        onChange?(stepper.doubleValue)
    }
}

// MARK: - Format

private final class FormatInspector: InspectorPane {
    private let style = NSPopUpButton()
    private let font = NSPopUpButton()
    private let size = PointsField(range: 1...1638, step: 1)
    private let traits = NSSegmentedControl()
    private let color = NSColorWell(style: .minimal)
    private let highlight = NSPopUpButton()
    private let alignmentControl = NSSegmentedControl()
    private let list = NSPopUpButton()
    private let indents = NSSegmentedControl()
    private let before = PointsField(range: 0...1584, step: 6)
    private let after = PointsField(range: 0...1584, step: 6)
    private let lineSpacing = NSPopUpButton()
    private let table = TableSection()
    private static let lineSpacings: [Double] = [1, 1.15, 1.5, 2, 2.5, 3]
    private static let highlights = ["yellow", "green", "cyan", "magenta", "red", "blue", "lightGray"]

    override init() {
        super.init()
        style.target = self
        style.action = #selector(styleChosen)
        font.target = self
        font.action = #selector(fontChosen)
        size.onChange = { [weak self] points in self?.editor?.setFontSize(points) }
        traits.segmentCount = 4
        traits.trackingMode = .selectAny
        for (index, symbol) in ["bold", "italic", "underline", "strikethrough"].enumerated() {
            traits.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
        }
        traits.target = self
        traits.action = #selector(traitsChanged)
        color.target = self
        color.action = #selector(colorChosen)
        highlight.target = self
        highlight.action = #selector(highlightChosen)
        highlight.addItem(withTitle: String(localized: "Highlight.None"))
        for name in Self.highlights {
            highlight.addItem(withTitle: String(localized: String.LocalizationValue("Highlight." + name)))
            highlight.lastItem?.representedObject = name
        }
        alignmentControl.segmentCount = 4
        for (index, alignment) in ParagraphAlignment.allCases.enumerated() {
            alignmentControl.setImage(NSImage(systemSymbolName: alignment.symbolName, accessibilityDescription: alignment.label), forSegment: index)
            alignmentControl.setToolTip(alignment.label, forSegment: index)
        }
        alignmentControl.trackingMode = .selectOne
        alignmentControl.target = self
        alignmentControl.action = #selector(alignmentChanged)
        list.addItems(withTitles: [
            String(localized: "Mac.List.None"), String(localized: "ActionBar.Bullets"), String(localized: "ActionBar.Numbering"),
        ])
        list.target = self
        list.action = #selector(listChosen)
        before.onChange = { [weak self] points in self?.editor?.setSpacing(before: Int(points * 20)) }
        after.onChange = { [weak self] points in self?.editor?.setSpacing(after: Int(points * 20)) }
        for multiple in Self.lineSpacings {
            lineSpacing.addItem(withTitle: multiple.formatted(.number.precision(.fractionLength(0...2))))
        }
        lineSpacing.target = self
        lineSpacing.action = #selector(lineSpacingChosen)
        indents.segmentCount = 2
        indents.trackingMode = .momentary
        for (index, item) in [("decrease.indent", "Mac.Menu.DecreaseIndent"), ("increase.indent", "Mac.Menu.IncreaseIndent")].enumerated() {
            let label = String(localized: String.LocalizationValue(item.1))
            indents.setImage(NSImage(systemSymbolName: item.0, accessibilityDescription: label), forSegment: index)
            indents.setToolTip(label, forSegment: index)
        }
        indents.target = self
        indents.action = #selector(indentChosen)
        indents.setContentHuggingPriority(.required, for: .horizontal)
        let listRow = NSStackView(views: [list, indents])
        list.setContentHuggingPriority(.defaultLow, for: .horizontal)

        addSection(String(localized: "ActionBar.Style"), [style])
        addSection(String(localized: "Format.Section.Text"), [
            font, row(String(localized: "Format.Text.Size"), size), traits,
            row(String(localized: "Mac.Format.Colour"), color, fills: false),
            row(String(localized: "Format.Section.Highlight"), highlight),
        ])
        addSection(String(localized: "ActionBar.Paragraph"), [
            alignmentControl, row(String(localized: "Mac.Format.List"), listRow),
            row(String(localized: "Mac.Format.SpacingBefore"), before),
            row(String(localized: "Mac.Format.SpacingAfter"), after),
            row(String(localized: "Paragraph.LineSpacing"), lineSpacing),
        ])
        addArrangedSubview(table)
        table.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        table.pane = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func refresh(editor: PageEditor?, state: EditorState) {
        let format = state.selectionFormat
        for control in [style, font, highlight, list, lineSpacing] as [NSControl] + [traits, alignmentControl, indents, color] {
            control.isEnabled = editor != nil
        }
        guard let editor else { return }
        StyleMenu.fill(style.menu!, for: editor, checking: false)
        if let index = style.itemArray.firstIndex(where: { item in
            let id = item.representedObject as? String
            let resolved = ParagraphStyleChoice(rawValue: id ?? "").flatMap { editor.document.styles.styleID(for: $0) } ?? id
            return resolved == format.styleID
        }) {
            style.selectItem(at: index)
        }

        var name = format.fontName ?? editor.document.styles.minorFont ?? NSFont.systemFont(ofSize: 12).familyName ?? ""
        if name == RunStyle.minorThemeFont { name = editor.document.styles.minorFont ?? name }
        if name == RunStyle.majorThemeFont { name = editor.document.styles.majorFont ?? name }
        if font.numberOfItems == 0 || font.lastItem?.representedObject as? Int != editor.document.fontNames.count {
            font.removeAllItems()
            let families = Array(Set(NSFontManager.shared.availableFontFamilies + editor.document.fontNames)).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            font.addItems(withTitles: families)
            font.lastItem?.representedObject = editor.document.fontNames.count
        }
        if name.hasPrefix(".") {
            // The system font, which has no family of its own to pick.
            let system = String(localized: "Mac.Format.SystemFont")
            if font.item(withTitle: system) == nil { font.insertItem(withTitle: system, at: 0) }
            font.selectItem(withTitle: system)
        } else {
            if font.item(withTitle: name) == nil { font.addItem(withTitle: name) }
            font.selectItem(withTitle: name)
        }
        size.value = Double(format.fontSize) / 2
        for (index, isOn) in [format.isBold, format.isItalic, format.isUnderlined, format.isStruckThrough].enumerated() {
            traits.setSelected(isOn, forSegment: index)
        }
        color.color = format.colorHex.flatMap { NSColor(hex: $0) } ?? .textColor
        highlight.selectItem(at: format.highlight.flatMap { Self.highlights.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
        alignmentControl.selectedSegment = ParagraphAlignment.allCases.firstIndex(of: format.alignment) ?? 0
        list.selectItem(at: format.listKind == .bulleted ? 1 : format.listKind == .numbered ? 2 : 0)
        before.value = Double(format.spacingBefore) / 20
        after.value = Double(format.spacingAfter) / 20
        let nearest = Self.lineSpacings.enumerated().min { abs($0.element - format.lineSpacing) < abs($1.element - format.lineSpacing) }
        lineSpacing.selectItem(at: nearest?.offset ?? 0)
        table.refresh(editor: editor)
    }

    @objc private func styleChosen() {
        guard let id = style.selectedItem?.representedObject as? String else { return }
        if let choice = ParagraphStyleChoice(rawValue: id) {
            editor?.applyParagraphStyle(choice)
        } else {
            editor?.applyParagraphStyle(id: id)
        }
    }

    @objc private func fontChosen() {
        guard let family = font.titleOfSelectedItem else { return }
        editor?.setFont(family == String(localized: "Mac.Format.SystemFont") ? nil : family)
    }

    @objc private func traitsChanged() {
        guard let editor else { return }
        let format = editor.state.selectionFormat
        let wanted = (0..<4).map { traits.isSelected(forSegment: $0) }
        if wanted[0] != format.isBold { editor.toggleBold() }
        if wanted[1] != format.isItalic { editor.toggleItalic() }
        if wanted[2] != format.isUnderlined { editor.toggleUnderline() }
        if wanted[3] != format.isStruckThrough { editor.toggleStrikethrough() }
    }

    @objc private func colorChosen() {
        editor?.setTextColor(color.color.rgbHex)
    }

    @objc private func highlightChosen() {
        editor?.setHighlight(highlight.selectedItem?.representedObject as? String)
    }

    @objc private func alignmentChanged() {
        let alignments = ParagraphAlignment.allCases
        guard alignments.indices.contains(alignmentControl.selectedSegment) else { return }
        editor?.setAlignment(alignments[alignmentControl.selectedSegment])
    }

    @objc private func listChosen() {
        guard let editor else { return }
        switch list.indexOfSelectedItem {
        case 1: if editor.state.selectionFormat.listKind != .bulleted { editor.toggleList(.bulleted) }
        case 2: if editor.state.selectionFormat.listKind != .numbered { editor.toggleList(.numbered) }
        default: editor.removeList()
        }
    }

    @objc private func indentChosen() {
        editor?.indent(by: indents.selectedSegment == 1 ? 1 : -1)
    }

    @objc private func lineSpacingChosen() {
        editor?.setSpacing(lineMultiple: Self.lineSpacings[max(0, lineSpacing.indexOfSelectedItem)])
    }
}

/// The table the selection is on: its cells' text, and rows and columns to add and take away.
private final class TableSection: NSStackView {
    weak var pane: InspectorPane?
    private var editor: PageEditor? { pane?.editor }
    private let grid = NSStackView()
    private let header = NSButton(checkboxWithTitle: String(localized: "Table.Look.HeaderRow"), target: nil, action: nil)
    private let startCell = NSPopUpButton()
    private let endCell = NSPopUpButton()
    private let formats = NSPopUpButton(frame: .zero, pullsDown: true)
    private var positions: [CellPosition] = []
    private var tableID: Table.ID?
    private var shown: Table?

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        let line = NSBox()
        line.boxType = .separator
        let title = NSTextField(labelWithString: String(localized: "Panel.Table.Title"))
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.textColor = .secondaryLabelColor
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 4
        header.target = self
        header.action = #selector(headerToggled)
        let rows = NSStackView(views: [
            Self.button(String(localized: "Mac.Table.AddRow"), self, #selector(addRow)),
            Self.button(String(localized: "Mac.Table.DeleteRow"), self, #selector(deleteRow)),
        ])
        rows.distribution = .fillEqually
        let columns = NSStackView(views: [
            Self.button(String(localized: "Mac.Table.AddColumn"), self, #selector(addColumn)),
            Self.button(String(localized: "Mac.Table.DeleteColumn"), self, #selector(deleteColumn)),
        ])
        columns.distribution = .fillEqually
        let delete = Self.button(String(localized: "ActionBar.DeleteTable"), self, #selector(deleteTable))
        let range = NSStackView(views: [startCell, NSTextField(labelWithString: "–"), endCell])
        startCell.widthAnchor.constraint(equalTo: endCell.widthAnchor).isActive = true
        startCell.setAccessibilityLabel(TableEditing.CellFormat.startLabel)
        endCell.setAccessibilityLabel(TableEditing.CellFormat.endLabel)
        startCell.target = self
        startCell.action = #selector(startChanged)
        formats.addItem(withTitle: TableEditing.CellFormat.title)
        for format in TableEditing.CellFormat.allCases {
            formats.addItem(withTitle: format.label)
            formats.lastItem?.representedObject = format
        }
        formats.target = self
        formats.action = #selector(formatCells)
        for view in [line, title, grid, range, formats, header, rows, columns, delete] {
            addArrangedSubview(view)
            if view !== title && view !== header { view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
        }
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private static func button(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .push
        return button
    }

    func refresh(editor: PageEditor) {
        guard let table = editor.selectedTable else {
            isHidden = true
            tableID = nil
            shown = nil
            return
        }
        isHidden = false
        header.state = table.rows.first?.isHeader == true ? .on : .off
        // The fields are rebuilt only when the table's shape or its text changed elsewhere.
        guard table != shown else { return }
        let focused = window?.firstResponder as? NSTextView
        if table.id == tableID, focused?.isFieldEditor == true, grid.arrangedSubviews.contains(where: { row in
            (row as? NSStackView)?.arrangedSubviews.contains { focused?.delegate === ($0 as? NSTextField) } == true
        }) {
            shown = table
            return
        }
        let cells = table.rows.enumerated().flatMap { row, value in
            TableEditing.gridStarts(of: value).map { CellPosition(row: row, column: $0) }
        }
        if tableID != table.id || cells != positions {
            positions = cells
            let labels = cells.map { "R\($0.row + 1)C\($0.column + 1)" }
            for picker in [startCell, endCell] {
                picker.removeAllItems()
                picker.addItems(withTitles: labels)
            }
        }
        tableID = table.id
        shown = table
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (rowIndex, row) in table.rows.prefix(30).enumerated() {
            let fields = row.cells.enumerated().map { cellIndex, cell -> NSTextField in
                let field = CellField(string: cell.plainText)
                field.row = rowIndex
                field.cellIndex = cellIndex
                field.target = self
                field.action = #selector(cellEdited(_:))
                field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                field.controlSize = .small
                return field
            }
            let line = NSStackView(views: fields)
            line.distribution = .fillEqually
            line.spacing = 4
            grid.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        }
    }

    private final class CellField: NSTextField {
        var row = 0
        var cellIndex = 0
    }

    private func edit(_ change: (inout Table) -> Void) {
        guard let editor, var table = editor.selectedTable else { return }
        change(&table)
        shown = table
        editor.replaceTable(table)
    }

    @objc private func startChanged() {
        endCell.selectItem(at: startCell.indexOfSelectedItem)
    }

    @objc private func formatCells() {
        guard let format = formats.selectedItem?.representedObject as? TableEditing.CellFormat,
              positions.indices.contains(startCell.indexOfSelectedItem), positions.indices.contains(endCell.indexOfSelectedItem) else { return }
        let start = positions[startCell.indexOfSelectedItem], end = positions[endCell.indexOfSelectedItem]
        edit { TableEditing.format(format, in: &$0, from: start, to: end) }
    }

    @objc private func cellEdited(_ sender: NSTextField) {
        guard let field = sender as? CellField, let editor, var table = editor.selectedTable,
              table.rows.indices.contains(field.row),
              table.rows[field.row].cells.indices.contains(field.cellIndex) else { return }
        let original = table.rows[field.row].cells[field.cellIndex].plainText
        guard field.stringValue != original else { return }
        if TableEditing.setText(field.stringValue, row: field.row, cell: field.cellIndex, in: &table) {
            shown = table
            editor.replaceTable(table)
        } else {
            field.stringValue = original
            NSSound.beep()
        }
    }

    private var lastRow: Int { max(0, (editor?.selectedTable?.rows.count ?? 1) - 1) }
    private var lastColumn: Int { max(0, (editor?.selectedTable?.columnCount ?? 1) - 1) }

    @objc private func addRow() { restructure { TableEditing.insertRow(in: &$0, at: lastRow, below: true) } }
    @objc private func deleteRow() { restructure { TableEditing.deleteRow(in: &$0, at: lastRow) } }
    @objc private func addColumn() { restructure { TableEditing.insertColumn(in: &$0, at: lastColumn, after: true) } }
    @objc private func deleteColumn() { restructure { TableEditing.deleteColumn(in: &$0, at: lastColumn) } }
    @objc private func headerToggled() { edit { TableEditing.setHeader(in: &$0, row: 0, header.state == .on) } }
    @objc private func deleteTable() { editor?.deleteSelectedTable() }

    /// A cell being typed in is finished first, as its field is about to be replaced.
    private func restructure(_ change: (inout Table) -> Void) {
        window?.makeFirstResponder(nil)
        edit(change)
        shown = nil
        if let editor { refresh(editor: editor) }
    }
}

// MARK: - Page

private final class PageInspector: InspectorPane {
    private struct Paper {
        var label: String
        var width: Int
        var height: Int
    }

    private static let papers = [
        Paper(label: "A4", width: 11906, height: 16838), Paper(label: "A5", width: 8391, height: 11906),
        Paper(label: "B5 (JIS)", width: 10319, height: 14571),
        Paper(label: String(localized: "PageSetup.Paper.Letter"), width: 12240, height: 15840),
        Paper(label: String(localized: "PageSetup.Paper.Legal"), width: 12240, height: 20160),
    ]
    private let paper = NSPopUpButton()
    private let orientationControl = NSSegmentedControl()
    private let top = PointsField(range: 0...720, step: 6)
    private let bottom = PointsField(range: 0...720, step: 6)
    private let left = PointsField(range: 0...720, step: 6)
    private let right = PointsField(range: 0...720, step: 6)
    private let pageAlignment = NSPopUpButton()
    private let gutter = PointsField(range: 0...720, step: 1)
    private let mirrored = NSTextField(wrappingLabelWithString: PageSetup.mirroredTitle)
    private let restartNumbers = NSButton(checkboxWithTitle: String(localized: "PageSetup.PageNumbers.Restart"), target: nil, action: nil)
    private let startLabel = NSTextField(labelWithString: "")
    private let startStepper = NSStepper()

    override init() {
        super.init()
        for item in Self.papers { paper.addItem(withTitle: item.label) }
        paper.target = self
        paper.action = #selector(paperChosen)
        orientationControl.segmentCount = 2
        orientationControl.setLabel(String(localized: "PageSetup.Portrait"), forSegment: 0)
        orientationControl.setLabel(String(localized: "PageSetup.Landscape"), forSegment: 1)
        orientationControl.trackingMode = .selectOne
        orientationControl.target = self
        orientationControl.action = #selector(orientationChosen)
        for (field, side) in [(top, 0), (bottom, 1), (left, 2), (right, 3)] {
            field.onChange = { [weak self] points in self?.setMargin(side, Int(points * 20)) }
        }
        pageAlignment.addItems(withTitles: PageSetup.VerticalAlignment.allCases.map(\.title))
        pageAlignment.target = self
        pageAlignment.action = #selector(pageAlignmentChosen)
        gutter.onChange = { [weak self] points in self?.editor?.updateSection { $0.gutter = Int((points * 20).rounded()) } }
        addSection(String(localized: "PageSetup.Section.Paper"), [paper, orientationControl, row(PageSetup.verticalTitle, pageAlignment)])
        addSection(String(localized: "PageSetup.Section.Margins"), [
            row(String(localized: "Mac.Page.Top"), top), row(String(localized: "Mac.Page.Bottom"), bottom),
            row(String(localized: "Mac.Page.Left"), left), row(String(localized: "Mac.Page.Right"), right),
            row(PageSetup.gutterTitle, gutter), mirrored,
        ])
        restartNumbers.target = self
        restartNumbers.action = #selector(restartToggled)
        startStepper.minValue = 0
        startStepper.maxValue = 9999
        startStepper.increment = 1
        startStepper.valueWraps = false
        startStepper.target = self
        startStepper.action = #selector(startChanged)
        let start = NSStackView(views: [startLabel, startStepper])
        start.spacing = 6
        addSection(String(localized: "PageSetup.Section.PageNumbers"), [restartNumbers, start])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func refresh(editor: PageEditor?, state: EditorState) {
        for control in [paper, orientationControl, pageAlignment, restartNumbers] as [NSControl] { control.isEnabled = editor != nil }
        guard let editor else { return }
        let setup = editor.currentSection.setup
        let short = min(setup.width, setup.height)
        let long = max(setup.width, setup.height)
        if let index = Self.papers.firstIndex(where: { abs($0.width - short) < 40 && abs($0.height - long) < 40 }) {
            paper.selectItem(at: index)
        } else {
            paper.select(nil)
        }
        orientationControl.selectedSegment = setup.isLandscape ? 1 : 0
        top.value = Double(setup.marginTop) / 20
        bottom.value = Double(setup.marginBottom) / 20
        left.value = Double(setup.marginLeft) / 20
        right.value = Double(setup.marginRight) / 20
        pageAlignment.selectItem(withTitle: setup.verticalAlignment.title)
        gutter.value = Double(setup.gutter) / 20
        mirrored.isHidden = !setup.mirrorMargins
        restartNumbers.state = setup.pageNumberStart != nil ? .on : .off
        startStepper.isEnabled = setup.pageNumberStart != nil
        startStepper.integerValue = setup.pageNumberStart ?? 1
        startLabel.stringValue = String(format: String(localized: "PageSetup.PageNumbers.StartAt"), setup.pageNumberStart ?? 1)
        startLabel.textColor = setup.pageNumberStart != nil ? .labelColor : .disabledControlTextColor
    }

    @objc private func restartToggled() {
        let restarts = restartNumbers.state == .on
        editor?.updateSection { $0.pageNumberStart = restarts ? 1 : nil }
    }

    @objc private func startChanged() {
        let start = startStepper.integerValue
        editor?.updateSection { $0.pageNumberStart = start }
    }

    @objc private func paperChosen() {
        let chosen = Self.papers[max(0, paper.indexOfSelectedItem)]
        editor?.updateSection { setup in
            let landscape = setup.isLandscape
            setup.width = landscape ? chosen.height : chosen.width
            setup.height = landscape ? chosen.width : chosen.height
        }
    }

    @objc private func pageAlignmentChosen() {
        let index = pageAlignment.indexOfSelectedItem
        guard PageSetup.VerticalAlignment.allCases.indices.contains(index) else { return }
        editor?.updateSection { $0.verticalAlignment = PageSetup.VerticalAlignment.allCases[index] }
    }

    @objc private func orientationChosen() {
        let landscape = orientationControl.selectedSegment == 1
        editor?.updateSection { setup in
            guard setup.isLandscape != landscape else { return }
            swap(&setup.width, &setup.height)
        }
    }

    private func setMargin(_ side: Int, _ twips: Int) {
        editor?.updateSection { setup in
            switch side {
            case 0: setup.marginTop = twips
            case 1: setup.marginBottom = twips
            case 2: setup.marginLeft = twips
            default: setup.marginRight = twips
            }
        }
    }
}

// MARK: - Review

private final class ReviewInspector: InspectorPane {
    private let restriction = NSTextField(wrappingLabelWithString: "")
    private let stopButton = NSButton()
    private lazy var refreshFields = NSButton(title: WordDocument.refreshFieldsTitle, target: self, action: #selector(updateFields))
    private let structure = NSStackView()
    private var shownChanges: [StructuralChange] = []
    private let marks = NSPopUpButton()
    private let markName = NSTextField()
    private lazy var addMark = NSButton(title: BookmarkAnchors.add, target: self, action: #selector(addBookmark))
    private lazy var renameMark = NSButton(title: BookmarkAnchors.renameTitle, target: self, action: #selector(renameBookmark))
    private lazy var deleteMark = NSButton(title: BookmarkAnchors.deleteTitle, target: self, action: #selector(deleteBookmark))
    private lazy var goMark = NSButton(title: BookmarkAnchors.go, target: self, action: #selector(goToBookmark))
    private lazy var refMark = NSButton(title: BookmarkAnchors.reference, target: self, action: #selector(referenceBookmark))
    private lazy var linkMark = NSButton(title: BookmarkAnchors.linkTitle, target: self, action: #selector(linkBookmark))
    private let formFields = NSStackView()
    private var shownFields: [WordFormField] = []
    private let tracking = NSButton(checkboxWithTitle: String(localized: "Review.TrackChanges"), target: nil, action: nil)
    private let author = NSTextField()
    private let comments = NSStackView()
    private let empty = NSTextField(labelWithString: String(localized: "Comments.None"))

    override init() {
        super.init()
        stopButton.target = self
        stopButton.action = #selector(stopProtection)
        addArrangedSubview(restriction)
        addArrangedSubview(stopButton)
        marks.target = self
        marks.action = #selector(chooseBookmark)
        markName.placeholderString = BookmarkAnchors.title
        addSection(BookmarkAnchors.title, [marks, goMark, markName, addMark, NSStackView(views: [renameMark, deleteMark]), linkMark, refMark])
        formFields.orientation = .vertical
        formFields.alignment = .leading
        formFields.spacing = 8
        formFields.isHidden = true
        addArrangedSubview(formFields)
        formFields.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        tracking.target = self
        tracking.action = #selector(trackingToggled)
        author.placeholderString = String(localized: "Comment.DefaultAuthor")
        author.stringValue = UserDefaults.standard.string(forKey: Reviewer.nameKey) ?? ""
        author.target = self
        author.action = #selector(authorChanged)
        structure.orientation = .vertical
        structure.alignment = .leading
        structure.isHidden = true
        comments.orientation = .vertical
        comments.alignment = .leading
        comments.spacing = 8
        empty.textColor = .secondaryLabelColor
        addSection(String(localized: "Review.Section.Changes"), [
            tracking, structure, refreshFields,
            buttons([
                button(String(localized: "Review.Accept"), #selector(DocumentTextView.acceptChange(_:))),
                button(String(localized: "Review.Reject"), #selector(DocumentTextView.rejectChange(_:))),
            ]),
            buttons([
                button(String(localized: "Review.Previous"), #selector(DocumentTextView.selectPreviousChange(_:))),
                button(String(localized: "Review.Next"), #selector(DocumentTextView.selectNextChange(_:))),
            ]),
            buttons([
                button(String(localized: "Review.AcceptAll"), #selector(DocumentTextView.acceptAllChanges(_:))),
                button(String(localized: "Review.RejectAll"), #selector(DocumentTextView.rejectAllChanges(_:))),
            ]),
            row(String(localized: "Comments.YourName"), author),
        ])
        addSection(String(localized: "Panel.Comments.Title"), [
            button(String(localized: "Comments.Add"), #selector(DocumentWindowController.addComment(_:))), empty, comments,
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// The review buttons act on the text view, wherever the focus is.
    override func button(_ title: String, _ action: Selector) -> NSButton {
        let button = super.button(title, action)
        button.target = nil
        if action == #selector(DocumentWindowController.addComment(_:)) { return button }
        button.target = self
        button.action = #selector(forward(_:))
        button.identifier = NSUserInterfaceItemIdentifier(NSStringFromSelector(action))
        return button
    }

    @objc private func forward(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, let textView = editor?.textView else { return }
        textView.perform(NSSelectorFromString(name), with: sender)
    }

    override func refresh(editor: PageEditor?, state: EditorState) {
        tracking.isEnabled = editor != nil
        guard let editor else { return }
        let protection = editor.document.protection
        tracking.isEnabled = protection == nil
        restriction.isHidden = protection == nil
        restriction.stringValue = protection?.label ?? ""
        stopButton.isHidden = protection?.requiresPassword != false
        stopButton.title = protection?.action ?? ""
        refreshFields.isEnabled = protection == nil
        let changes = editor.document.structuralChanges
        if changes != shownChanges {
            shownChanges = changes
            structure.arrangedSubviews.forEach { $0.removeFromSuperview() }
            structure.isHidden = changes.isEmpty
            for change in changes {
                structure.addArrangedSubview(NSTextField(wrappingLabelWithString: change.label))
                let choices = [true, false].map { accept in
                    let title = accept ? String(localized: "Review.Accept") : String(localized: "Review.Reject")
                    let choice = NSButton(title: title, target: self, action: #selector(resolveStructure(_:)))
                    choice.identifier = NSUserInterfaceItemIdentifier(change.id)
                    choice.tag = accept ? 1 : 0
                    return choice
                }
                structure.addArrangedSubview(buttons(choices))
            }
        }
        for row in structure.arrangedSubviews {
            for case let button as NSButton in row.subviews { button.isEnabled = protection == nil }
        }
        let names = BookmarkAnchors.names(in: editor.document.body).filter { !BookmarkAnchors.isHidden($0) }
        if names != marks.itemTitles {
            let selected = marks.titleOfSelectedItem
            marks.removeAllItems()
            marks.addItems(withTitles: names)
            if let selected, names.contains(selected) { marks.selectItem(withTitle: selected) }
        }
        marks.isEnabled = !names.isEmpty
        goMark.isEnabled = marks.isEnabled
        addMark.isEnabled = protection == nil
        for button in [renameMark, deleteMark, linkMark, refMark] { button.isEnabled = protection == nil && !names.isEmpty }
        showForms(editor.document.inspectorFields)
        tracking.state = editor.document.trackRevisions ? .on : .off
        let selected = Set(state.selectedCommentIDs)
        let all = editor.document.comments
        empty.isHidden = !all.isEmpty
        comments.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for comment in all {
            let card = CommentCard(
                comment: comment, styles: editor.document.styles,
                quote: comment.parentParaID == nil ? editor.commentQuote(comment.id) : nil,
                isReply: comment.parentParaID != nil, isSelected: selected.contains(comment.id)
            )
            card.onSelect = { [weak editor] in editor?.selectComment(comment.id) }
            card.onResolve = { [weak editor] in editor?.setCommentDone(comment.id, !comment.isDone) }
            card.onDelete = { [weak editor] in editor?.deleteComment(comment.id) }
            card.onReply = { [weak self, weak editor] in
                self?.inspector?.windowController?.promptForComment(title: String(localized: "Comments.Reply")) { text in
                    editor?.reply(to: comment.id, text: text)
                }
            }
            card.onEdit = { [weak self, weak editor] in
                self?.inspector?.windowController?.promptForComment(
                    title: String(localized: "Comments.Edit"), initial: comment.text
                ) { text in editor?.editComment(comment.id, text: text) }
            }
            comments.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: comments.widthAnchor).isActive = true
        }
    }

    @objc private func updateFields() { editor?.updateFields() }

    @objc private func resolveStructure(_ sender: NSButton) {
        guard let editor, let id = sender.identifier?.rawValue else { return }
        editor.flush()
        guard editor.document.resolveStructure(id, accept: sender.tag == 1) else { return }
        editor.commitDocument(scope: .review)
    }

    @objc private func chooseBookmark() { markName.stringValue = marks.titleOfSelectedItem ?? "" }

    @objc private func referenceBookmark() {
        guard let editor, let name = marks.titleOfSelectedItem else { return }
        editor.flush()
        guard let text = Fields.bookmarkTexts(in: editor.document.body)[name] else { return }
        let position = editor.selection.location
        let shown = text.isEmpty ? name : text.replacingOccurrences(of: "\n", with: " ")
        let field = Fields.inlines(code: "REF " + name + " \\h", result: shown, format: editor.runBox(forTypingAt: position).format)
        let result = NSMutableAttributedString(string: shown, attributes: editor.typingAttributes(at: position))
        let first = (shown as NSString).rangeOfComposedCharacterSequence(at: 0)
        result.addAttribute(.librettoMarkers, value: MarkersBox(Array(field.prefix(3))), range: first)
        editor.storage.beginEditing()
        editor.storage.insert(result, at: position)
        editor.attach([field[4]], at: position + result.length, nearText: false)
        editor.storage.endEditing()
        editor.selection = NSRange(location: position + result.length, length: 0)
        editor.sync(scope: .other)
    }

    @objc private func goToBookmark() {
        guard let editor, let name = marks.titleOfSelectedItem,
              let range = BookmarkAnchors.ranges(in: editor.storage, trailing: editor.trailingMarkers)[name] else { return }
        editor.selection = range
        editor.selectionDidChange()
        editor.textView.scrollRangeToVisible(range)
        markName.stringValue = name
    }

    @objc private func addBookmark() {
        guard let editor else { return }
        editor.flush()
        let name = markName.stringValue.trimmed
        guard !name.isEmpty, name == BookmarkAnchors.validName(name),
              !marks.itemTitles.contains(where: { $0.lowercased() == name.lowercased() }) else { NSSound.beep(); return }
        let id = editor.document.nextBookmarkID
        let range = editor.selection
        editor.storage.beginEditing()
        editor.attach([BookmarkAnchors.start(id: id, name: name)], at: range.location, nearText: true)
        editor.attach([BookmarkAnchors.end(id: id)], at: NSMaxRange(range), nearText: range.length == 0)
        editor.storage.endEditing()
        editor.sync(scope: .other)
        marks.selectItem(withTitle: name)
    }

    @objc private func renameBookmark() { changeBookmark(to: markName.stringValue.trimmed) }
    @objc private func deleteBookmark() { changeBookmark(to: nil) }

    private func changeBookmark(to replacement: String?) {
        guard let editor, let name = marks.titleOfSelectedItem else { return }
        editor.flush()
        guard editor.document.changeBookmark(name, to: replacement) else { NSSound.beep(); return }
        editor.commitDocument(scope: .other)
        markName.stringValue = replacement ?? ""
    }

    @objc private func linkBookmark() {
        guard let editor, let name = marks.titleOfSelectedItem else { return }
        let range = editor.selectedLink?.range ?? editor.selection
        let text = (editor.storage.string as NSString).substring(with: range)
        editor.makeLink(address: "#" + name, text: text.isEmpty ? name : text)
    }

    @objc private func stopProtection() {
        guard let editor else { return }
        editor.flush()
        guard editor.document.stopProtection() else { return }
        shownFields = []
        editor.commitDocument(scope: .stopProtection)
    }

    private func showForms(_ fields: [WordFormField]) {
        guard fields != shownFields else { return }
        shownFields = fields
        formFields.arrangedSubviews.forEach { $0.removeFromSuperview() }
        formFields.isHidden = fields.isEmpty
        guard !fields.isEmpty else { return }
        var heading = ""
        for field in fields {
            let title = field.id.hasPrefix("margin/") ? WordDocument.marginsHeading
                : field.id.hasPrefix("box/") ? WordDocument.textBoxesHeading
                : field.id.hasPrefix("embedded/") ? WordDocument.embeddedHeading
                : field.id.hasPrefix("picture/") ? WordDocument.picturesHeading
                : field.id.hasPrefix("property/") ? WordDocument.propertiesHeading : WordFormField.heading
            if title != heading {
                formFields.addArrangedSubview(header(title))
                heading = title
            }
            let control: NSControl
            switch field.kind {
            case .picture:
                control = NSButton(title: String(localized: "Insert.Picture"), target: nil, action: nil)
            case .checkbox:
                let box = NSButton(checkboxWithTitle: field.title, target: nil, action: nil)
                box.state = field.value == "1" ? .on : .off
                control = box
            case .list:
                let menu = NSPopUpButton()
                menu.addItems(withTitles: field.options)
                menu.selectItem(withTitle: field.value)
                if !field.options.contains(field.value) { menu.select(nil) }
                control = menu
            case .combo:
                let combo = NSComboBox()
                combo.addItems(withObjectValues: field.options)
                combo.stringValue = field.value
                control = combo
            case .date:
                let picker = NSDatePicker()
                picker.datePickerElements = .yearMonthDay
                picker.datePickerStyle = .textFieldAndStepper
                picker.dateValue = dateFormat.date(from: field.value) ?? Date()
                control = picker
            case .text, .number:
                control = NSTextField(string: field.value)
            }
            control.identifier = NSUserInterfaceItemIdentifier(field.id)
            control.target = self
            control.action = #selector(answer(_:))
            control.isEnabled = !field.locked && editor?.document.allowsForms == true
            control.setAccessibilityLabel(field.title)
            if field.kind != .checkbox { formFields.addArrangedSubview(NSTextField(labelWithString: field.title)) }
            formFields.addArrangedSubview(control)
            control.widthAnchor.constraint(equalTo: formFields.widthAnchor).isActive = true
        }
    }

    private var dateFormat: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    @objc private func answer(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue else { return }
        if shownFields.first(where: { $0.id == id })?.kind == .picture {
            guard let window else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.png, .jpeg, .gif]
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url, let bytes = try? Data(contentsOf: url), NSImage(data: bytes) != nil else { return }
                self?.applyAnswer(id, value: bytes.base64EncodedString())
            }
            return
        }
        let value: String
        if let menu = sender as? NSPopUpButton { value = menu.titleOfSelectedItem ?? "" }
        else if let box = sender as? NSButton { value = box.state == .on ? "1" : "0" }
        else if let picker = sender as? NSDatePicker { value = dateFormat.string(from: picker.dateValue) }
        else { value = sender.stringValue }
        applyAnswer(id, value: value)
    }

    private func applyAnswer(_ id: String, value: String) {
        guard let editor else { return }
        editor.flush()
        guard editor.document.editInspectorField(id, value: value) else {
            shownFields = []
            showForms(editor.document.inspectorFields)
            if let window {
                let alert = NSAlert()
                alert.messageText = WordFormField.invalid
                alert.beginSheetModal(for: window)
            }
            return
        }
        editor.commitDocument(scope: .form(id, value))
    }

    @objc private func trackingToggled() {
        editor?.setTracking(tracking.state == .on)
    }

    @objc private func authorChanged() {
        let name = author.stringValue.trimmed
        UserDefaults.standard.set(name.isEmpty ? nil : name, forKey: Reviewer.nameKey)
    }
}

/// A comment: who wrote it and when, what it says, and the text it is on.
private final class CommentCard: NSView {
    var onSelect: (() -> Void)?
    var onResolve: (() -> Void)?
    var onDelete: (() -> Void)?
    var onReply: (() -> Void)?
    var onEdit: (() -> Void)?
    private let isSelected: Bool

    init(comment: Comment, styles: StyleSheet, quote: String?, isReply: Bool, isSelected: Bool) {
        self.isSelected = isSelected
        super.init(frame: .zero)
        wantsLayer = true
        let author = NSTextField(labelWithString: comment.author)
        author.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        let date = NSTextField(labelWithString: Self.date(comment.date))
        date.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        date.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [author, date])
        let text = NSTextField(wrappingLabelWithString: comment.text)
        let formatted = NSMutableAttributedString()
        for run in comment.formattedText(styles: styles).runs {
            var traits: NSFontDescriptor.SymbolicTraits = []
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            let base = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: base.pointSize) ?? base,
            ]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if run.link != nil { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            formatted.append(NSAttributedString(
                string: String(comment.formattedText(styles: styles)[run.range].characters), attributes: attributes
            ))
        }
        text.attributedStringValue = formatted
        text.textColor = comment.isDone ? .secondaryLabelColor : .labelColor
        var views: [NSView] = [heading]
        if let quote, !quote.isEmpty {
            let quoted = NSTextField(wrappingLabelWithString: "“" + quote + "”")
            quoted.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            quoted.textColor = .secondaryLabelColor
            quoted.maximumNumberOfLines = 2
            views.append(quoted)
        }
        views.append(text)
        let actions = NSStackView(views: [
            Self.link(String(localized: comment.isDone ? "Comments.Reopen" : "Comments.Resolve"), self, #selector(resolve)),
            Self.link(String(localized: "Comments.Reply"), self, #selector(reply)),
            Self.link(String(localized: "Comments.Edit"), self, #selector(edit)),
            Self.link(String(localized: "Comments.Delete"), self, #selector(delete)),
        ])
        actions.spacing = 10
        if !isReply { views.append(actions) } else { actions.arrangedSubviews[0].isHidden = true; views.append(actions) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: isReply ? 20 : 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(comment.author + ": " + comment.text)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.backgroundColor = (isSelected ? NSColor.systemYellow.withAlphaComponent(0.22) : NSColor.quaternaryLabelColor).cgColor
    }

    override func mouseDown(with event: NSEvent) { onSelect?() }

    private static func link(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.isBordered = false
        button.contentTintColor = .linkColor
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return button
    }

    private static func date(_ text: String?) -> String {
        guard let text, let date = ISO8601DateFormatter().date(from: text) else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    @objc private func resolve() { onResolve?() }
    @objc private func reply() { onReply?() }
    @objc private func edit() { onEdit?() }
    @objc private func delete() { onDelete?() }
}

extension NSColor {
    /// A colour from six-digit RGB, as OOXML writes one.
    convenience init?(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).suffix(6)
        guard digits.count == 6, let value = Int(digits, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1
        )
    }
}
