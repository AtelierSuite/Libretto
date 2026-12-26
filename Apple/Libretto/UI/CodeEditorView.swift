import LibrettoEngine
import SwiftUI
import UIKit

/// Code mode: a source file as a code editor shows it. The text runs the
/// width of the screen in a monospaced font, numbered line by line and
/// coloured by its syntax, and long lines scroll sideways rather than wrap.
struct CodeEditorView: UIViewRepresentable {
    @Binding var document: WordDocument
    var language: SourceLanguage
    var state: EditorState
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> CodeEditorController {
        CodeEditorController(document: document, language: language, scheme: colorScheme)
    }

    func makeUIView(context: Context) -> CodeEditorContainer {
        let controller = context.coordinator
        state.codeEditor = controller
        connect(controller)
        // For the menu that changes it, once this update is over.
        let detected = controller.indentUnit
        let state = state
        Task { if state.codeIndentUnit == nil { state.codeIndentUnit = detected } }
        return controller.view
    }

    func updateUIView(_ view: CodeEditorContainer, context: Context) {
        let controller = context.coordinator
        connect(controller)
        if let unit = state.codeIndentUnit { controller.indentUnit = unit }
        controller.update(document: document, scheme: colorScheme)
    }

    static func dismantleUIView(_ view: CodeEditorContainer, coordinator: CodeEditorController) {
        // Typing not yet handed over would otherwise be lost with the view.
        coordinator.flush()
    }

    private func connect(_ controller: CodeEditorController) {
        let binding = $document
        let state = state
        controller.onChange = { document in
            state.pendingScope = .typing
            binding.wrappedValue = document
        }
        controller.onGoToLine = { state.isGoingToLine = true }
    }
}

/// Keeps the code editor's text and the document in step.
///
/// The editor holds plain text. Typing is handed to the document a moment
/// later, as a paragraph for each line; a document changed from elsewhere,
/// such as by an undo, replaces the text.
@MainActor
final class CodeEditorController: NSObject, UITextViewDelegate, @MainActor NSTextStorageDelegate {
    private(set) var document: WordDocument
    private let language: SourceLanguage
    private var scheme: ColorScheme
    let view: CodeEditorContainer
    private var textView: CodeTextView { view.textView }
    private var syncTask: Task<Void, Never>?
    /// Set while the editor makes an edit itself, so it is not taken for typing.
    private var isEditing = false
    /// The syntax colouring, kept so that an edit colours only the lines around it. Bracket matching
    /// and auto-closing read the tokens it last coloured by.
    private var coloring = SyntaxColoring()
    private var typing: CodeTyping
    /// The bracket beside the caret and the one it pairs with, while there is such a pair.
    private(set) var matchedBrackets: [Int] = []
    /// The words in the text, for completions, as it was last handed over.
    private var words = CodeWordIndex()
    private var suggestionBar: CodeSuggestionBar?

    /// Hands a changed document to whoever owns it.
    var onChange: ((WordDocument) -> Void)?

    /// What Tab and the indent commands put before a line: what the file's
    /// lines are indented with, unless another is chosen.
    var indentUnit: IndentUnit

    /// Asks whoever owns the editor for a line to go to, as ⌘L does.
    var onGoToLine: (() -> Void)? {
        get { textView.onGoToLine }
        set { textView.onGoToLine = newValue }
    }

    init(document: WordDocument, language: SourceLanguage, scheme: ColorScheme) {
        self.document = document
        self.language = language
        self.scheme = scheme
        let text = PlainText.text(of: document)
        typing = CodeTyping(language: language)
        indentUnit = IndentUnit.detect(in: text) ?? .standard
        view = CodeEditorContainer()
        super.init()
        textView.delegate = self
        textView.textStorage.delegate = self
        textView.language = language
        textView.editor = self
        let symbols = CodeSuggestions.symbols(for: language)
        if !symbols.isEmpty {
            let bar = CodeSuggestionBar(symbols: symbols)
            bar.onTab = { [weak self] in self?.insertTab() }
            bar.onSymbol = { [weak self] symbol in self?.textView.insertText(symbol) }
            bar.onCompletion = { [weak self] completion in self?.accept(completion) }
            textView.inputAccessoryView = bar
            suggestionBar = bar
        }
        setText(text)
    }

    // MARK: - Suggestions

    /// The word being typed before the caret, if completions can finish it.
    private var typedWord: NSRange? {
        let selection = textView.selectedRange
        guard selection.length == 0, textView.markedTextRange == nil else { return nil }
        return CodeSuggestions.wordRange(before: selection.location, in: textView.text as NSString, language: language)
    }

    private func refreshWords() {
        guard suggestionBar != nil else { return }
        words = CodeWordIndex(text: textView.text, language: language, skipping: typedWord)
    }

    private func updateSuggestions() {
        guard let suggestionBar else { return }
        guard textView.isFirstResponder, let range = typedWord else {
            suggestionBar.show([])
            return
        }
        let prefix = (textView.text as NSString).substring(with: range)
        suggestionBar.show(CodeSuggestions.completions(for: prefix, language: language, words: words, limit: 10))
    }

    /// Puts a completion in place of the word being typed.
    func accept(_ completion: CodeCompletion) {
        guard let range = typedWord else { return }
        let edit = CodeSuggestions.edit(
            accepting: completion, replacing: range, in: textView.text as NSString, language: language, indent: indentUnit
        )
        isEditing = true
        textView.selectedRange = edit.range
        textView.insertText(edit.replacement)
        textView.selectedRange = edit.selection
        isEditing = false
        typing.selectionDidChange(edit.selection, in: textView.text as NSString)
        updateSuggestions()
    }

    /// Takes a document from the owner, showing its text if it is not the
    /// text the editor already has.
    func update(document new: WordDocument, scheme newScheme: ColorScheme) {
        let schemeChanged = newScheme != scheme
        scheme = newScheme
        guard new != document else {
            if schemeChanged { highlight() }
            return
        }
        document = new
        let text = PlainText.text(of: new)
        if text != textView.text {
            // The document's own version wins over typing not yet handed over.
            syncTask?.cancel()
            syncTask = nil
            setText(text)
        } else if schemeChanged {
            highlight()
        }
    }

    /// Hands over typing that is still waiting.
    func flush() {
        guard syncTask != nil else { return }
        sync()
    }

    /// Opens the find bar, with replacing.
    func showFind() {
        if !textView.isFirstResponder { textView.becomeFirstResponder() }
        textView.findInteraction?.presentFindNavigator(showingReplace: true)
    }

    // MARK: - Indent

    /// Tab: indents the selected lines, where the selection runs onto another,
    /// and otherwise types an indent in place of the selection.
    func insertTab() {
        let text = textView.text as NSString
        let selection = textView.selectedRange
        if IndentUnit.selectsLines(selection, in: text) {
            indent()
        } else {
            apply(indentUnit.insertion(in: text, at: selection))
        }
    }

    /// Puts a level of indent before each line the selection is on.
    func indent() {
        apply(indentUnit.indent(textView.text as NSString, selection: textView.selectedRange))
    }

    /// Takes a level of indent from each line the selection is on.
    func outdent() {
        apply(indentUnit.outdent(textView.text as NSString, selection: textView.selectedRange))
    }

    private func apply(_ edit: IndentEdit?) {
        guard let edit else { return }
        let storage = textView.textStorage
        textView.inputDelegate?.textWillChange(textView)
        storage.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: view.textAttributes))
        textView.inputDelegate?.textDidChange(textView)
        textView.selectedRange = edit.selection
        textViewDidChange(textView)
    }

    // MARK: - Go to line

    /// How many lines the text has, the most a line to go to can be.
    var lineCount: Int { PlainText.lineCount(of: textView.text) }

    /// Puts the caret at the start of line `number`, counting from 1, and
    /// scrolls it into view. A number past the end is the last line.
    func goToLine(_ number: Int) {
        if !textView.isFirstResponder { textView.becomeFirstResponder() }
        let location = PlainText.location(ofLine: number, in: textView.text)
        textView.selectedRange = NSRange(location: location, length: 0)
        // Laid out up to the line first, so it is scrolled to where it really is.
        textView.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: location))
        guard let position = textView.selectedTextRange?.start else { return }
        let caret = textView.caretRect(for: position)
        guard caret.minY.isFinite else { return }
        // A line's height to spare either side, so the line is not hard against an edge.
        textView.scrollRectToVisible(caret.insetBy(dx: 0, dy: -caret.height), animated: false)
        view.selectionDidChange()
    }

    private func setText(_ text: String) {
        let selection = textView.selectedRange
        textView.textStorage.setAttributedString(NSAttributedString(string: text, attributes: view.textAttributes))
        let length = (text as NSString).length
        let location = min(selection.location, length)
        textView.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
        typing.reset()
        textDidChange()
        refreshWords()
    }

    private func highlight() {
        coloring.apply(language, to: textView.textStorage, scheme: scheme, plainColor: .label)
    }

    private func textDidChange() {
        highlight()
        view.textDidChange()
        matchBrackets()
    }

    /// Marks the bracket beside the caret and its pair, while the caret is in the text.
    private func matchBrackets() {
        let selection = textView.selectedRange
        if selection.length == 0, let pair = CodeTyping.matchingBracket(
            at: selection.location, in: textView.text as NSString, tokens: coloring.tokens
        ) {
            matchedBrackets = [pair.bracket, pair.match]
        } else {
            matchedBrackets = []
        }
        view.markBrackets(textView.isFirstResponder ? matchedBrackets : [])
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.sync()
        }
    }

    private func sync() {
        syncTask?.cancel()
        syncTask = nil
        refreshWords()
        document.body = PlainText.body(from: textView.text, format: PlainText.codeFormat)
        // A character the file's encoding cannot write makes it UTF-8, as it is saved.
        document.textEncoding = document.textEncoding.fitting(textView.text)
        onChange?(document)
    }

    // MARK: - Text view

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // Text still being composed, as with a Japanese keyboard, is the keyboard's until it is committed.
        guard !isEditing, textView.markedTextRange == nil,
              let edit = typing.edit(
                  replacing: range, with: text, in: textView.text as NSString, tokens: coloring.tokens
              )
        else { return true }
        isEditing = true
        if !edit.movesOnly {
            textView.selectedRange = edit.range
            if edit.replacement.isEmpty {
                textView.deleteBackward()
            } else {
                textView.insertText(edit.replacement)
            }
        }
        textView.selectedRange = edit.selection
        isEditing = false
        updateSuggestions()
        return false
    }

    func textViewDidChange(_ textView: UITextView) {
        // The typed text takes the editor's look, not the colour of what it follows.
        textView.typingAttributes = view.textAttributes
        textDidChange()
        scheduleSync()
        if !isEditing { updateSuggestions() }
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        if !isEditing { typing.selectionDidChange(textView.selectedRange, in: textView.text as NSString) }
        view.selectionDidChange()
        matchBrackets()
        if !isEditing { updateSuggestions() }
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        matchBrackets()
        updateSuggestions()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        matchBrackets()
        updateSuggestions()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        view.gutter.setNeedsDisplay()
    }

    // MARK: - Text storage

    func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorage.EditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        // Colouring changes attributes only, which leave the colouring as it is.
        guard editedMask.contains(.editedCharacters) else { return }
        coloring.noteEdit(editedRange, changeInLength: delta)
        view.noteEdit(editedRange, changeInLength: delta)
        // Colour inside processEditing so layout only ever sees the final colours, never an uncoloured flash.
        coloring.apply(language, to: textStorage, scheme: scheme, plainColor: .label, wrapsEditing: false)
    }
}

// MARK: - Views

/// The line numbers beside the text, and the text.
final class CodeEditorContainer: UIView {
    let textView: CodeTextView
    let gutter = LineNumberGutter()
    /// Scrolls the text sideways. The text view, as wide as its widest line,
    /// scrolls up and down within it, and the line numbers stay put.
    private let sideways = UIScrollView()
    /// Points, from the text's leading edge to the end of its widest line.
    private var widestLine: CGFloat = 0
    /// Where the widest line is, its line break left out, kept in step with edits so that one
    /// elsewhere has only its own lines measured.
    private var widestLineRange = NSRange(location: 0, length: 0)
    /// What the edit since the text was last measured left, unless the whole text is to be measured:
    /// as it is at first, after more than one edit, and after one that may have made the widest line narrower.
    private var unmeasuredEdit: NSRange?
    private var measuresWholeText = true
    /// The editor runs under the keyboard; its text scrolls clear of it.
    private lazy var keyboard = KeyboardOverlap(view: self)
    /// The brackets marked as a pair, and what marks them, behind the text.
    private var markedBrackets: [Int] = []
    private var bracketMarks: [UIView] = []

    /// The text's size before Dynamic Type scales it, which pinching and
    /// ⌘+ and ⌘− change, and which is kept for the next file opened.
    private(set) var pointSize = CodeEditorContainer.storedPointSize
    static let defaultPointSize: CGFloat = 14
    static let pointSizes: ClosedRange<CGFloat> = 8...32
    private static let pointSizeKey = "CodeEditor.PointSize"
    /// How much a pinch's scale is softened: fingers spread twice as far
    /// apart make the text about 1.4 times the size.
    private static let pinchDamping: CGFloat = 0.5
    private var pinchStartSize: CGFloat = 0

    private(set) var font = UIFont.monospacedSystemFont(ofSize: CodeEditorContainer.defaultPointSize, weight: .regular)
    private var characterWidth: CGFloat = 0

    /// How the text is set: tabs four characters wide, as most editors have them.
    var textAttributes: [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.defaultTabInterval = 4 * characterWidth
        style.tabStops = []
        style.lineHeightMultiple = 1.15
        return [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: style]
    }

    override init(frame: CGRect) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = UnwrappedTextContainer()
        layoutManager.addTextContainer(container)
        textView = CodeTextView(frame: .zero, textContainer: container)
        super.init(frame: frame)

        backgroundColor = .systemBackground
        textView.container = self
        sideways.showsVerticalScrollIndicator = false
        sideways.alwaysBounceHorizontal = false
        sideways.isDirectionalLockEnabled = true
        sideways.contentInsetAdjustmentBehavior = .never
        sideways.addSubview(textView)
        gutter.textView = textView
        addSubview(sideways)
        addSubview(gutter)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        applyFont()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.applyFont()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let gutterWidth = gutter.preferredWidth
        gutter.frame = CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        sideways.frame = CGRect(x: gutterWidth, y: 0, width: bounds.width - gutterWidth, height: bounds.height)
        // A character to spare, for the caret after the end of the widest line.
        let inset = textView.textContainerInset
        let needed = ceil(widestLine + characterWidth + inset.left + inset.right
            + textView.textContainer.lineFragmentPadding * 2)
        let width = max(sideways.bounds.width, needed)
        textView.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        sideways.contentSize = CGSize(width: width, height: bounds.height)
        let keyboardInset = keyboard.contentInset(for: textView)
        if textView.contentInset.bottom != keyboardInset {
            textView.contentInset.bottom = keyboardInset
            textView.verticalScrollIndicatorInsets.bottom = keyboardInset
        }
        sideways.horizontalScrollIndicatorInsets.bottom = keyboard.height
    }

    // MARK: Text size

    private static var storedPointSize: CGFloat {
        let stored = UserDefaults.standard.double(forKey: pointSizeKey)
        return stored > 0 ? min(max(stored, pointSizes.lowerBound), pointSizes.upperBound) : defaultPointSize
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartSize = pointSize
            // Two fingers would otherwise scroll too, fighting the text held under them.
            setScrollingEnabled(false)
        case .changed:
            setPointSize(pinchStartSize * pow(gesture.scale, Self.pinchDamping), keeping: gesture.location(in: self))
        case .ended, .cancelled, .failed:
            setScrollingEnabled(true)
            storePointSize()
        default:
            break
        }
    }

    private func setScrollingEnabled(_ isEnabled: Bool) {
        textView.panGestureRecognizer.isEnabled = isEnabled
        sideways.panGestureRecognizer.isEnabled = isEnabled
    }

    func adjustPointSize(by step: CGFloat) {
        setPointSize(pointSize + step, keeping: nil)
        storePointSize()
    }

    func resetPointSize() {
        setPointSize(Self.defaultPointSize, keeping: nil)
        storePointSize()
    }

    private func storePointSize() {
        UserDefaults.standard.set(Double(pointSize), forKey: Self.pointSizeKey)
    }

    /// Sets the text at `size`, keeping the text under `anchor`, a point in
    /// this view, where it was on screen.
    private func setPointSize(_ size: CGFloat, keeping anchor: CGPoint?) {
        // Quarter points: smooth to the eye, without laying out again for every hair of movement.
        let size = (min(max(size, Self.pointSizes.lowerBound), Self.pointSizes.upperBound) * 4).rounded() / 4
        guard size != pointSize else { return }
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let inset = textView.textContainerInset

        // What is under the anchor, and where in it.
        var anchored: (index: Int, rect: CGRect, point: CGPoint)?
        if let anchor, layoutManager.numberOfGlyphs > 0 {
            let inText = convert(anchor, to: textView)
            let point = CGPoint(x: inText.x - inset.left, y: inText.y - inset.top)
            let glyph = layoutManager.glyphIndex(for: point, in: container)
            let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            anchored = (layoutManager.characterIndexForGlyph(at: glyph), rect, point)
        }

        pointSize = size
        applyFont()

        guard let anchor, let anchored else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: anchored.index)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let scale = anchored.rect.height > 0 ? rect.height / anchored.rect.height : 1
        let point = CGPoint(
            x: rect.minX + (anchored.point.x - anchored.rect.minX) * scale,
            y: rect.minY + (anchored.point.y - anchored.rect.minY) * scale
        )
        let top = -textView.adjustedContentInset.top
        let bottom = max(top, textView.contentSize.height + textView.adjustedContentInset.bottom - textView.bounds.height)
        textView.contentOffset.y = min(max(point.y + inset.top - anchor.y, top), bottom)
        let right = max(0, sideways.contentSize.width - sideways.bounds.width)
        sideways.contentOffset.x = min(max(point.x + inset.left - (anchor.x - sideways.frame.minX), 0), right)
    }

    /// Sets the text, the line numbers and everything measured from them at the current size.
    private func applyFont() {
        let metrics = UIFontMetrics(forTextStyle: .body)
        font = metrics.scaledFont(for: .monospacedSystemFont(ofSize: pointSize, weight: .regular), compatibleWith: traitCollection)
        characterWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        gutter.textFont = font
        gutter.font = metrics.scaledFont(
            for: .monospacedDigitSystemFont(ofSize: pointSize * 6 / 7, weight: .regular), compatibleWith: traitCollection
        )
        let attributes = textAttributes
        let storage = textView.textStorage
        storage.beginEditing()
        // Font and spacing only, so the syntax colours stay.
        storage.addAttributes(
            [.font: font, .paragraphStyle: attributes[.paragraphStyle] as Any],
            range: NSRange(location: 0, length: storage.length)
        )
        storage.endEditing()
        textView.typingAttributes = attributes
        (widestLine, widestLineRange) = measureWidestLine()
        measuresWholeText = false
        unmeasuredEdit = nil
        setNeedsLayout()
        layoutIfNeeded()
        gutter.setNeedsDisplay()
        layoutBracketMarks()
    }

    // MARK: Changes

    /// Notes an edit to the text's characters, `range` being what it left and `delta` how much
    /// longer it made the text, so that only the lines it changed are measured again.
    func noteEdit(_ range: NSRange, changeInLength delta: Int) {
        guard !measuresWholeText else { return }
        guard unmeasuredEdit == nil else {
            measuresWholeText = true
            return
        }
        unmeasuredEdit = range
        // Where the edit was, before it.
        let replaced = NSRange(location: range.location, length: range.length - delta)
        let widest = widestLineRange
        if NSMaxRange(replaced) <= widest.location, replaced.location < widest.location || replaced.length == 0 {
            // Before the widest line, or typed at its start: it moves along. Lines joined onto it are measured.
            widestLineRange.location += delta
        } else if replaced.location >= NSMaxRange(widest) {
            // After it, where it stays. Lines joined onto it are measured.
        } else if replaced.length == 0, !(textView.textStorage.string as NSString)
            .substring(with: range).contains(where: \.isNewline) {
            // Typed within it, which can only make it wider.
            widestLineRange.length += delta
        } else {
            // Something of it taken away, or broken onto another line: it may no longer be the widest.
            measuresWholeText = true
        }
    }

    func textDidChange() {
        let gutterWidth = gutter.preferredWidth
        let widest = widestLine
        gutter.textDidChange()
        measureEditedLines()
        if gutter.preferredWidth != gutterWidth || widestLine != widest {
            setNeedsLayout()
            layoutIfNeeded()
        }
        gutter.setNeedsDisplay()
    }

    func selectionDidChange() {
        gutter.setNeedsDisplay()
        guard textView.isFirstResponder, let range = textView.selectedTextRange else { return }
        // Keep the caret in view sideways; the text view keeps it in view up and down.
        let caret = textView.caretRect(for: range.end)
        guard caret.minX.isFinite else { return }
        let margin = characterWidth * 4
        sideways.scrollRectToVisible(CGRect(x: caret.minX - margin, y: 0, width: margin * 2, height: 1), animated: false)
    }

    /// Marks the characters at `positions`, a bracket and its pair, behind the text.
    func markBrackets(_ positions: [Int]) {
        markedBrackets = positions
        while bracketMarks.count > positions.count { bracketMarks.removeLast().removeFromSuperview() }
        while bracketMarks.count < positions.count {
            let mark = UIView()
            mark.backgroundColor = .systemYellow.withAlphaComponent(0.4)
            mark.layer.cornerRadius = 3
            mark.isUserInteractionEnabled = false
            textView.insertSubview(mark, at: 0)
            bracketMarks.append(mark)
        }
        layoutBracketMarks()
    }

    private func layoutBracketMarks() {
        let layoutManager = textView.layoutManager
        let inset = textView.textContainerInset
        for (mark, position) in zip(bracketMarks, markedBrackets) {
            let glyphs = layoutManager.glyphRange(
                forCharacterRange: NSRange(location: position, length: 1), actualCharacterRange: nil
            )
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
            mark.frame = rect.offsetBy(dx: inset.left, dy: inset.top).insetBy(dx: -1, dy: 0)
        }
    }

    /// Measures the lines changed since they were last measured, or the
    /// whole text where an edit may have made the widest line narrower.
    private func measureEditedLines() {
        defer {
            measuresWholeText = false
            unmeasuredEdit = nil
        }
        guard !measuresWholeText else {
            (widestLine, widestLineRange) = measureWidestLine()
            return
        }
        guard let edit = unmeasuredEdit else { return }
        let string = textView.textStorage.string as NSString
        guard NSMaxRange(edit) <= string.length else {
            (widestLine, widestLineRange) = measureWidestLine()
            return
        }
        let edited = measureWidestLine(in: string.lineRange(for: edit))
        if edited.width >= widestLine { (widestLine, widestLineRange) = edited }
    }

    /// The widest line of the lines in `range`, all of them when it is
    /// `nil`, and where it is. Columns times the width of a character, the
    /// font being monospaced, except on lines with characters beyond ASCII,
    /// which may be wider and are measured.
    private func measureWidestLine(in range: NSRange? = nil) -> (width: CGFloat, range: NSRange) {
        let string = textView.textStorage.string as NSString
        let range = range ?? NSRange(location: 0, length: string.length)
        let tabColumns = 4
        var widest: (width: CGFloat, range: NSRange) = (0, NSRange(location: range.location, length: 0))
        var columns = 0
        var lineStart = range.location
        var isASCII = true
        func endLine(at end: Int) {
            let line = NSRange(location: lineStart, length: end - lineStart)
            let width: CGFloat
            if isASCII {
                width = CGFloat(columns) * characterWidth
            } else {
                let text = string.substring(with: line)
                    .replacingOccurrences(of: "\t", with: String(repeating: " ", count: tabColumns))
                width = (text as NSString).size(withAttributes: [.font: font]).width
            }
            if width > widest.width { widest = (width, line) }
            columns = 0
            isASCII = true
            lineStart = end + 1
        }
        for index in range.location..<NSMaxRange(range) {
            switch string.character(at: index) {
            case 0x0A: endLine(at: index)
            case 0x09: columns += tabColumns - columns % tabColumns
            case let unit where unit >= 0x80:
                isASCII = false
                columns += 1
            default: columns += 1
            }
        }
        endLine(at: NSMaxRange(range))
        return widest
    }
}

/// Lays the text out with no width to wrap at, whatever width the text view
/// gives it. The text view widens with the widest line as it is typed, and
/// were the lines laid out to its width, every character typed on that line
/// would lay the whole text out again.
final class UnwrappedTextContainer: NSTextContainer {
    override var size: CGSize {
        get { super.size }
        set { super.size = CGSize(width: .greatestFiniteMagnitude, height: newValue.height) }
    }
}

/// The editor's text view: plain text only, with none of the help meant for prose.
final class CodeTextView: UITextView {
    weak var container: CodeEditorContainer?
    /// Whose comment markers ⌘/ writes.
    var language = SourceLanguage.plainText
    weak var editor: CodeEditorController?
    /// Asks for a line to go to.
    var onGoToLine: (() -> Void)?

    /// Undo is the document's history's, which takes typing as it is handed over.
    private let disabledUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.disableUndoRegistration()
        return manager
    }()

    override var undoManager: UndoManager? { disabledUndoManager }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: "+", modifierFlags: .command, action: #selector(biggerCommand)),
            UIKeyCommand(input: "=", modifierFlags: .command, action: #selector(biggerCommand)),
            UIKeyCommand(input: "-", modifierFlags: .command, action: #selector(smallerCommand)),
            UIKeyCommand(input: "0", modifierFlags: .command, action: #selector(actualSizeCommand)),
            UIKeyCommand(
                title: String(localized: "CodeEditor.ToggleComment"), action: #selector(toggleComment),
                input: "/", modifierFlags: .command
            ),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(tabCommand)),
            UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(outdentCommand)),
            UIKeyCommand(
                title: String(localized: "Paragraph.Indent.Increase"), action: #selector(indentCommand),
                input: "]", modifierFlags: .command
            ),
            UIKeyCommand(
                title: String(localized: "Paragraph.Indent.Decrease"), action: #selector(outdentCommand),
                input: "[", modifierFlags: .command
            ),
            UIKeyCommand(
                title: String(localized: "CodeEditor.GoToLine"), action: #selector(goToLineCommand),
                input: "l", modifierFlags: .command
            ),
        ].map { command in
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func biggerCommand() { container?.adjustPointSize(by: 1) }
    @objc private func smallerCommand() { container?.adjustPointSize(by: -1) }
    @objc private func actualSizeCommand() { container?.resetPointSize() }
    @objc private func tabCommand() { editor?.insertTab() }
    @objc private func indentCommand() { editor?.indent() }
    @objc private func outdentCommand() { editor?.outdent() }
    @objc private func goToLineCommand() { onGoToLine?() }

    /// Comments out the current or selected lines, or uncomments them. The
    /// change reaches the controller as typing does.
    @objc func toggleComment() {
        guard isEditable, let edit = CodeComments.toggle(in: text, selection: selectedRange, language: language),
              let start = position(from: beginningOfDocument, offset: edit.range.location),
              let end = position(from: start, offset: edit.range.length),
              let range = textRange(from: start, to: end) else { return }
        replace(range, withText: edit.replacement)
        selectedRange = edit.selection
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(toggleComment) { return isEditable && language.commentMarkers != nil }
        return super.canPerformAction(action, withSender: sender)
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        backgroundColor = .clear
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 120, right: 24)
        allowsEditingTextAttributes = false
        dataDetectorTypes = []
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        isFindInteractionEnabled = true
        accessibilityIdentifier = "codeText"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}

/// Numbers each line of the text view beside it, the line with the caret
/// in it brighter than the rest.
final class LineNumberGutter: UIView {
    weak var textView: UITextView?
    var font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    /// The text's font, whose baseline the numbers sit on.
    var textFont = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    /// Where each line starts, in UTF-16 offsets.
    private var lineStarts: [Int] = [0]
    private static let padding: CGFloat = 12

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Wide enough for the last line's number, and never narrower than three digits.
    var preferredWidth: CGFloat {
        let digits = max(3, String(lineStarts.count).count)
        let width = (String(repeating: "0", count: digits) as NSString).size(withAttributes: [.font: font]).width
        return ceil(width) + Self.padding * 2
    }

    func textDidChange() {
        guard let string = textView?.text as NSString? else { return }
        var starts = [0]
        var location = 0
        while location < string.length {
            let found = string.range(
                of: "\n", options: .literal, range: NSRange(location: location, length: string.length - location)
            )
            guard found.location != NSNotFound else { break }
            starts.append(found.location + 1)
            location = found.location + 1
        }
        lineStarts = starts
    }

    /// The index of the line holding the character at `location`.
    private func line(at location: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low
    }

    override func draw(_ rect: CGRect) {
        guard let textView else { return }
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let inset = textView.textContainerInset
        let top = textView.contentOffset.y - inset.top
        let caretLine = line(at: textView.selectedRange.location)

        func drawNumber(_ index: Int, in fragment: CGRect) {
            let isCaretLine = index == caretLine
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: isCaretLine ? UIColor.label : UIColor.secondaryLabel,
            ]
            let number = String(index + 1) as NSString
            let size = number.size(withAttributes: attributes)
            // Set on the text's baseline, whatever the two fonts' sizes.
            let baseline = fragment.minY - top + (fragment.height - textFont.lineHeight) / 2 + textFont.ascender
            number.draw(
                at: CGPoint(x: bounds.width - Self.padding - size.width, y: baseline - font.ascender),
                withAttributes: attributes
            )
        }

        let visible = CGRect(x: 0, y: top, width: container.size.width, height: bounds.height)
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            let location = layoutManager.characterIndexForGlyph(at: range.location)
            let line = self.line(at: location)
            // Only where a line starts, should one ever wrap.
            if self.lineStarts[line] == location { drawNumber(line, in: fragment) }
        }
        // The empty line after a final newline has a fragment of its own.
        let extra = layoutManager.extraLineFragmentRect
        if extra.height > 0, extra.maxY >= top, extra.minY <= top + bounds.height {
            drawNumber(lineStarts.count - 1, in: extra)
        }
    }
}
