import AppKit
import LibrettoEngine

/// The code editor's text, with the line the insertion point is on lightly
/// highlighted, and its lines indented and outdented a level at a time.
final class CodeTextView: NSTextView {
    /// Whose comment markers Toggle Comment writes.
    var language = SourceLanguage.plainText
    /// Where the current line is drawn, so it can be redrawn when the insertion point leaves it.
    private var highlightedRect: NSRect?

    /// What Tab and the indent commands put before a line: what the file's
    /// lines are indented with, unless another is chosen.
    var indentUnit: IndentUnit = .standard

    /// The words in the text, for completions, as it was last handed over.
    var words = CodeWordIndex()
    private var autoComplete: Task<Void, Never>?
    private var isAccepting = false
    private lazy var popup: CodeCompletionPopup = {
        let popup = CodeCompletionPopup()
        popup.onAccept = { [weak self] in self?.accept($0) }
        return popup
    }()

    // MARK: - Completions

    override var rangeForUserCompletion: NSRange {
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(),
              let range = CodeSuggestions.wordRange(before: selection.location, in: string as NSString, language: language)
        else { return NSRange(location: NSNotFound, length: 0) }
        return range
    }

    /// Esc and Show Completions offer them with the first chosen.
    override func complete(_ sender: Any?) {
        showCompletions(selectingFirst: true)
    }

    /// Offers completions a moment after a word of two letters or more is typed,
    /// or at once while they are already offered.
    func suggestAfterTyping() {
        autoComplete?.cancel()
        guard !isAccepting, language != .plainText, rangeForUserCompletion.location != NSNotFound,
              rangeForUserCompletion.length >= 2 || popup.isVisible else { return hideCompletions() }
        if popup.isVisible { return showCompletions(selectingFirst: false) }
        autoComplete = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.window?.firstResponder === self,
                  self.rangeForUserCompletion.length >= 2 else { return }
            self.showCompletions(selectingFirst: false)
        }
    }

    func hideCompletions() {
        autoComplete?.cancel()
        popup.hide()
    }

    private func showCompletions(selectingFirst: Bool) {
        let range = rangeForUserCompletion
        guard language != .plainText, range.location != NSNotFound, let window else { return hideCompletions() }
        let prefix = (string as NSString).substring(with: range)
        let completions = CodeSuggestions.completions(for: prefix, language: language, words: words, limit: 20)
        let anchor = firstRect(forCharacterRange: range, actualRange: nil)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        popup.show(
            completions, under: anchor, in: window, font: font ?? .monospacedSystemFont(ofSize: 13, weight: .regular),
            language: language, scheme: dark ? .dark : .light, selectingFirst: selectingFirst
        )
    }

    /// A completion chosen goes in as its template says, indented as its line is.
    private func accept(_ completion: CodeCompletion) {
        let range = rangeForUserCompletion
        hideCompletions()
        guard range.location != NSNotFound else { return }
        let edit = CodeSuggestions.edit(accepting: completion, replacing: range, in: string as NSString, language: language, indent: indentUnit)
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        isAccepting = true
        defer { isAccepting = false }
        textStorage?.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: typingAttributes))
        didChangeText()
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    /// While completions are offered, the arrows move through them, Return and Tab take the one chosen and Esc puts them away.
    override func doCommand(by selector: Selector) {
        guard popup.isVisible else { return super.doCommand(by: selector) }
        switch selector {
        case #selector(moveDown(_:)): popup.move(by: 1)
        case #selector(moveUp(_:)): popup.move(by: -1)
        case #selector(cancelOperation(_:)): hideCompletions()
        case #selector(insertNewline(_:)), #selector(insertTab(_:)):
            if let index = popup.selectedIndex {
                accept(popup.completions[index])
            } else {
                hideCompletions()
                super.doCommand(by: selector)
            }
        default:
            hideCompletions()
            super.doCommand(by: selector)
        }
    }

    override func resignFirstResponder() -> Bool {
        hideCompletions()
        return super.resignFirstResponder()
    }

    override func menu(for event: NSEvent) -> NSMenu? { super.menu(for: event)?.inAppAppearance() }

    override func mouseDown(with event: NSEvent) {
        hideCompletions()
        super.mouseDown(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { hideCompletions() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lineRect = currentLineRect(), lineRect.intersects(rect) else { return }
        NSColor.textColor.withAlphaComponent(0.05).setFill()
        lineRect.fill()
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        refreshCurrentLine()
    }

    override func didChangeText() {
        super.didChangeText()
        refreshCurrentLine()
    }

    /// Comments out the current or selected lines, or uncomments them. The
    /// change reaches the delegate as typing does.
    @objc func toggleComment(_ sender: Any?) {
        guard isEditable, let edit = CodeComments.toggle(in: string, selection: selectedRange(), language: language),
              shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
    }

    // MARK: - Indent

    /// Indents the selected lines, where the selection runs onto another,
    /// and otherwise types an indent in place of the selection.
    override func insertTab(_ sender: Any?) {
        let text = string as NSString
        if IndentUnit.selectsLines(selectedRange(), in: text) {
            increaseIndent(sender)
        } else {
            apply(indentUnit.insertion(in: text, at: selectedRange()))
        }
    }

    override func insertBacktab(_ sender: Any?) {
        decreaseIndent(sender)
    }

    /// Puts a level of indent before each line the selection is on.
    @objc func increaseIndent(_ sender: Any?) {
        apply(indentUnit.indent(string as NSString, selection: selectedRange()))
    }

    /// Takes a level of indent from each line the selection is on.
    @objc func decreaseIndent(_ sender: Any?) {
        apply(indentUnit.outdent(string as NSString, selection: selectedRange()))
    }

    /// Indents with the unit a menu item stands for, its tag being the unit's.
    @objc func chooseIndentUnit(_ sender: NSMenuItem) {
        guard let unit = IndentUnit(id: sender.tag) else { return }
        indentUnit = unit
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(chooseIndentUnit(_:)):
            (item as? NSMenuItem)?.state = item.tag == indentUnit.id ? .on : .off
            return true
        case #selector(increaseIndent(_:)), #selector(decreaseIndent(_:)):
            return isEditable
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    /// Makes the edit as typing would, so the editor hands it to the document.
    private func apply(_ edit: IndentEdit?) {
        guard let edit, isEditable, shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: typingAttributes))
        didChangeText()
        setSelectedRange(edit.selection)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleComment(_:)) { return isEditable && language.commentMarkers != nil }
        return super.validateMenuItem(menuItem)
    }

    private func refreshCurrentLine() {
        if let highlightedRect { setNeedsDisplay(highlightedRect) }
        highlightedRect = currentLineRect()
        if let highlightedRect { setNeedsDisplay(highlightedRect) }
    }

    /// The whole width of the line, every row of it where it wraps, while nothing is selected.
    private func currentLineRect() -> NSRect? {
        guard let layoutManager, let textContainer, selectedRange().length == 0 else { return nil }
        let text = string as NSString
        let location = selectedRange().location
        var rect: NSRect
        if location >= text.length, text.length == 0 || text.character(at: text.length - 1) == 0x0A {
            // After a final line break, on the empty line the layout keeps apart.
            rect = layoutManager.extraLineFragmentRect
        } else {
            let line = text.lineRange(for: NSRange(location: min(location, text.length), length: 0))
            let glyphs = layoutManager.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
            rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        }
        guard !rect.isEmpty || rect.height > 0 else { return nil }
        rect.origin.x = 0
        rect.size.width = bounds.width
        rect.origin.y += textContainerOrigin.y
        return rect
    }
}
