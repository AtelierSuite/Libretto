import LibrettoEngine
import UIKit

/// Editing a table cell where it is on the page: a text view laid over the
/// cell, holding its paragraphs as the page shows them, read back into the
/// cell when editing ends.
@MainActor
final class CellEditingSession: NSObject, UITextViewDelegate {
    let tableID: Table.ID
    let position: CellPosition
    let editor = CellEditorView()
    /// The cell's last paragraph, which carries its properties when its mark is not in the text.
    private var finalParagraph = Paragraph()
    private var trailingMarkers: [Inline] = []
    private var context: RenderContext
    private var original: [Block] = []
    private var pendingInsertion: NSRange?
    weak var controller: DocumentTextController?
    private var isEnding = false

    init(tableID: Table.ID, position: CellPosition, blocks: [Block], context: RenderContext) {
        self.tableID = tableID
        self.position = position
        self.context = context
        super.init()
        show(blocks, context: context)
        original = self.blocks
        editor.delegate = self
        editor.session = self
    }

    func show(_ blocks: [Block], context: RenderContext) {
        self.context = context
        let rendered = DocumentRenderer.render(blocks, context: context)
        finalParagraph = rendered.finalParagraph
        trailingMarkers = rendered.trailingMarkers
        let selection = editor.selectedRange
        editor.attributedText = rendered.string
        let location = min(selection.location, rendered.string.length)
        editor.selectedRange = NSRange(location: location, length: min(selection.length, rendered.string.length - location))
    }

    /// What the cell holds as edited, or `nil` if it is as it was.
    var editedBlocks: [Block]? {
        let blocks = blocks
        return blocks == original ? nil : blocks
    }

    var blocks: [Block] {
        AttributedReader.blocks(
            from: editor.attributedText, finalParagraph: finalParagraph, trailingMarkers: trailingMarkers
        ).blocks
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        pendingInsertion = nil
        guard let controller, let revision = controller.insertionRevision else { return true }
        let storage = textView.textStorage
        guard range.length > 0, textView.markedTextRange == nil else {
            pendingInsertion = text.isEmpty ? nil : NSRange(location: range.location, length: (text as NSString).length)
            return true
        }
        let isBackspace = text.isEmpty && textView.selectedRange.length == 0
            && textView.selectedRange.location == NSMaxRange(range)
        var attributes = storage.attributes(at: range.location, effectiveRange: nil)
        attributes[.attachment] = nil
        for key in librettoPositionalKeys { attributes[key] = nil }
        let box = attributes[.librettoRun] as? RunBox
        attributes[.librettoRun] = RunBox(box?.format ?? RunFormat(), hyperlink: box?.hyperlink, revision: revision)
        storage.beginEditing()
        let end = NSMaxRange(range) - controller.markDeleted(in: range, of: storage)
        storage.insert(NSAttributedString(string: text, attributes: attributes), at: end)
        let caret = isBackspace ? range.location : end + (text as NSString).length
        DocumentRenderer.restyle(
            storage, paragraphsIn: NSRange(location: range.location, length: max(0, caret - range.location)),
            finalParagraph: finalParagraph, context: context
        )
        storage.endEditing()
        textView.selectedRange = NSRange(location: caret, length: 0)
        controller.fitCellEditor()
        return false
    }

    func textViewDidChange(_ textView: UITextView) {
        if let pendingInsertion {
            self.pendingInsertion = nil
            controller?.markInserted(
                pendingInsertion, in: textView.textStorage, finalParagraph: finalParagraph, context: context
            )
        }
        controller?.fitCellEditor()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard !isEnding else { return }
        isEnding = true
        controller?.endCellEditing()
    }

    /// Tab goes on to the next cell, Shift-Tab back to the one before.
    func moveToCell(forward: Bool) {
        isEnding = true
        controller?.endCellEditing(thenMove: forward ? 1 : -1)
    }
}

final class CellEditorView: UITextView {
    weak var session: CellEditingSession?

    init() {
        super.init(frame: .zero, textContainer: nil)
        isScrollEnabled = false
        backgroundColor = .systemBackground
        layer.borderColor = UIColor.tintColor.cgColor
        layer.borderWidth = 1.5
        layer.cornerRadius = 2
        textContainerInset = UIEdgeInsets(
            top: TableRenderer.verticalPadding, left: TableRenderer.horizontalPadding,
            bottom: TableRenderer.verticalPadding, right: TableRenderer.horizontalPadding
        )
        textContainer.lineFragmentPadding = 0
        allowsEditingTextAttributes = false
        smartInsertDeleteType = .no
        accessibilityIdentifier = "cellEditor"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(nextCell)),
            UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(previousCell)),
        ].map { command in
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func nextCell() { session?.moveToCell(forward: true) }
    @objc private func previousCell() { session?.moveToCell(forward: false) }
}

extension DocumentTextController: UIGestureRecognizerDelegate {
    /// The table row picture at a point in the text view, and the point within it.
    private func tableRow(at point: CGPoint) -> (attachment: BlockAttachment, table: Table, rect: CGRect, localX: CGFloat)? {
        guard storage.length > 0 else { return nil }
        if let row = layoutManager.placedFloats.last(where: { $0.isTableRow && $0.contains(point) }),
           row.location < storage.length, let attachment = storage.attribute(.attachment, at: row.location, effectiveRange: nil) as? BlockAttachment,
           case .table(let table) = attachment.block {
            return (attachment, table, row.frame, point.applying(row.tableTransform.inverted()).x)
        }
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < storage.length,
              let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? BlockAttachment,
              attachment.rowID != nil, case .table(let table) = attachment.block else { return nil }
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard rect.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        return (attachment, table, rect, point.x)
    }

    /// The cell a point falls in: its position, and its frame in the text view.
    private func cell(at point: CGPoint) -> (table: Table, position: CellPosition, frame: CGRect)? {
        guard let (attachment, table, rect, localX) = tableRow(at: point),
              let rowIndex = table.rows.firstIndex(where: { $0.id == attachment.rowID }) else { return nil }
        let widths = attachment.columnWidths
        let x = localX - rect.minX
        let row = table.rows[rowIndex]
        let starts = TableEditing.gridStarts(of: row)
        for (index, cell) in row.cells.enumerated() {
            let (start, width) = TableRenderer.cellBounds(table, widths: widths, column: starts[index], span: cell.gridSpan)
            guard x >= start, x < start + width else { continue }
            var position = CellPosition(row: rowIndex, column: starts[index])
            // A cell that carries on a merge is edited as the cell it merges with.
            while position.row > 0, let at = TableEditing.cellIndex(in: table.rows[position.row], coveringColumn: position.column),
                  table.rows[position.row].cells[at].verticalMerge == .continue {
                position.row -= 1
            }
            return (table, position, CGRect(x: rect.minX + start + 0.5, y: rect.minY, width: width, height: rect.height))
        }
        return nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: textView)
        return cell(at: point) != nil || floatingImage(at: point) != nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc func tappedTableCell(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let point = gesture.location(in: textView)
        // A floating picture is picked out by its character, which takes no room in the text.
        if let location = floatingImage(at: point) {
            DispatchQueue.main.async {
                self.textView.selectedRange = NSRange(location: location, length: 1)
                self.selectionDidChange()
            }
            return
        }
        guard let (table, position, _) = cell(at: point) else { return }
        beginCellEditing(table: table, at: position)
    }

    /// Lays an editor over a cell, holding its text.
    func beginCellEditing(table: Table, at position: CellPosition) {
        if cellSession != nil { endCellEditing() }
        guard let table = currentTable(table.id) ?? Optional(table), table.rows.indices.contains(position.row),
              let index = TableEditing.cellIndex(in: table.rows[position.row], coveringColumn: position.column) else { return }
        let appearance = TableStyling.appearances(of: table, styles: document.styles)[position.row][index]
        let session = CellEditingSession(
            tableID: table.id, position: position, blocks: table.rows[position.row].cells[index].blocks,
            context: TableStyling.context(context, for: appearance)
        )
        session.controller = self
        fillCellEditor(session, appearance: appearance)
        cellSession = session
        textView.addSubview(session.editor)
        fitCellEditor()
        session.editor.becomeFirstResponder()
        session.editor.selectedRange = NSRange(location: session.editor.textStorage.length, length: 0)
    }

    private func fillCellEditor(_ session: CellEditingSession, appearance: CellAppearance) {
        session.editor.backgroundColor = appearance.fillHex
            .flatMap { AdaptiveColor.platformColor(hex: $0, for: scheme, isText: false) } ?? .systemBackground
    }

    /// Keeps the cell editor, and what was typed in it, over its cell when the pages are drawn afresh.
    func refreshCellEditor(restyling: Bool) {
        guard let session = cellSession else { return }
        guard let table = currentTable(session.tableID), table.rows.indices.contains(session.position.row),
              let index = TableEditing.cellIndex(in: table.rows[session.position.row], coveringColumn: session.position.column)
        else {
            cellSession = nil
            session.editor.removeFromSuperview()
            return
        }
        if restyling {
            let appearance = TableStyling.appearances(of: table, styles: document.styles)[session.position.row][index]
            session.show(session.blocks, context: TableStyling.context(context, for: appearance))
            fillCellEditor(session, appearance: appearance)
        }
        fitCellEditor()
    }

    /// The table as the text has it now.
    private func currentTable(_ id: Table.ID) -> Table? {
        guard let range = lineRange(ofBlock: id),
              let box = storage.attribute(.librettoBlock, at: NSMaxRange(range) - 1, effectiveRange: nil) as? BlockBox,
              case .table(let table) = box.block else { return nil }
        return table
    }

    /// Sizes the editor to the cell, and to its text if that is taller.
    func fitCellEditor() {
        guard let session = cellSession, let table = currentTable(session.tableID),
              let rowRange = lineRange(ofBlock: session.tableID) else { return }
        // The row's picture: the attachment for this row on the table's line.
        guard table.rows.indices.contains(session.position.row),
              let index = TableEditing.cellIndex(in: table.rows[session.position.row], coveringColumn: session.position.column)
        else { return }
        let startRow = session.position.row
        let merge = table.verticalMerges.first { $0[0].row == startRow && $0[0].cell == index }
        let endRow = merge?.last?.row ?? startRow
        let rowIDs = Set(table.rows[startRow...endRow].map(\.id))
        var rowRect: CGRect?
        var transform = CGAffineTransform.identity
        var widths: [CGFloat] = []
        storage.enumerateAttribute(.attachment, in: rowRange) { value, range, stop in
            guard let attachment = value as? BlockAttachment, let id = attachment.rowID, rowIDs.contains(id) else { return }
            let glyph = layoutManager.glyphIndexForCharacter(at: range.location)
            widths = attachment.columnWidths
            let placed = layoutManager.placedFloats.first { $0.isTableRow && $0.location == range.location }
            if let placed { transform = placed.tableTransform }
            let frame = placed?.frame
                ?? layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            if let previous = rowRect, abs(frame.minX - previous.minX) > 1 || abs(frame.minY - previous.maxY) > 2 {
                stop.pointee = true
                return
            }
            rowRect = rowRect?.union(frame) ?? frame
            if id == table.rows[endRow].id { stop.pointee = true }
        }
        guard let rowRect else { return }
        let (start, width) = TableRenderer.cellBounds(
            table, widths: widths, column: session.position.column, span: table.rows[session.position.row].cells[index].gridSpan
        )
        let appearances = TableStyling.resolvedAppearances(of: table, styles: context.styles)
        if appearances.indices.contains(session.position.row), appearances[session.position.row].indices.contains(index) {
            let margins = appearances[session.position.row][index].margins
            session.editor.textContainerInset = UIEdgeInsets(
                top: margins.top, left: margins.left, bottom: margins.bottom, right: margins.right
            )
        }
        let fitted = session.editor.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let spare = max(0, rowRect.height - fitted.height)
        switch appearances[startRow][index].verticalAlignment {
        case .top: break
        case .center: session.editor.textContainerInset.top += spare / 2
        case .bottom: session.editor.textContainerInset.top += spare
        }
        session.editor.transform = .identity
        session.editor.frame = CGRect(
            x: rowRect.minX + start + 0.5, y: rowRect.minY, width: width, height: max(rowRect.height, fitted.height)
        )
        session.editor.center = session.editor.center.applying(transform)
        session.editor.transform = CGAffineTransform(rotationAngle: atan2(transform.b, transform.a))
    }

    /// Reads the edited text back into its cell, and, with `step`, edits the next cell or the one before.
    func endCellEditing(thenMove step: Int = 0) {
        guard let session = cellSession else { return }
        cellSession = nil
        session.editor.removeFromSuperview()
        guard var table = currentTable(session.tableID), table.rows.indices.contains(session.position.row),
              let index = TableEditing.cellIndex(in: table.rows[session.position.row], coveringColumn: session.position.column)
        else { return }
        if let blocks = session.editedBlocks {
            table.rows[session.position.row].cells[index].blocks = blocks
            replaceTable(table)
        }
        guard step != 0 else { return }
        // Cells in reading order: along the row, then on to the next.
        var positions: [CellPosition] = []
        for (rowIndex, row) in table.rows.enumerated() {
            for (cellIndex, cell) in row.cells.enumerated() where cell.verticalMerge != .continue {
                positions.append(CellPosition(row: rowIndex, column: TableEditing.gridStarts(of: row)[cellIndex]))
            }
        }
        guard let current = positions.firstIndex(of: session.position) else { return }
        let next = current + step
        guard positions.indices.contains(next) else { return }
        beginCellEditing(table: table, at: positions[next])
    }
}
