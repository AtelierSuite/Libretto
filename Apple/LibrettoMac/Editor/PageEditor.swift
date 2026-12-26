import AppKit
import LibrettoEngine
import SwiftUI
import UniformTypeIdentifiers

/// The page view's editor: one text view holding the whole document, laid
/// out in pages, kept in step with the model.
///
/// The text is a rendering of the document with the model riding along in
/// its attributes. Typing edits the text, and a moment later the text is
/// read back into blocks and handed to the document; formatting commands
/// change the model in the attributes, restyle what they touched and hand
/// the result over at once. When the document changes from elsewhere — an
/// undo, the inspector — the text is rendered afresh.
@MainActor
final class PageEditor: NSObject, NSTextViewDelegate {
    var document: WordDocument
    var scheme: ColorScheme
    let storage = NSTextStorage()
    let layoutManager: PageLayoutManager
    let container = PageTextContainer()
    let textView: DocumentTextView
    let canvas: PageCanvasView
    let state: EditorState

    /// The last section's page, which a change of page setup is told by.
    private var baseGeometry: PageGeometry
    /// The pages as laid out, each section's at its own size.
    var geometry: PageGeometry { layoutManager.geometry }
    var context: RenderContext
    private let images = ImageStore()
    /// The body the text was last rendered from or read back as.
    private var lastBody: [Block] = []
    var finalParagraph = Paragraph()
    var trailingMarkers: [Inline] = []
    var pageCount = 1
    /// Each comment's text, by comment ID, as of the last layout.
    var commentRanges: [String: NSRange] = [:]
    /// When this editing session's tracked changes are dated: one date for
    /// them all, so what is typed in a session reads as one change.
    let revisionDate = Reviewer.now
    private var pendingInsertion: NSRange?
    private var syncTask: Task<Void, Never>?
    /// Formatting chosen with nothing selected, for the text typed next.
    /// The text's length when it was chosen tells typing apart from moving
    /// the caret.
    private var typingFormat: (format: RunFormat, location: Int, length: Int)?

    /// Hands a changed document to whoever owns it.
    var onChange: ((WordDocument, EditScope) -> Void)?

    init(document: WordDocument, scheme: ColorScheme, state: EditorState) {
        self.document = document
        self.scheme = scheme
        self.state = state
        baseGeometry = PageGeometry(setup: document.pageSetup, gap: PageCanvasView.pageGap)
        context = RenderContext(document: document, scheme: scheme, images: images)
        layoutManager = PageLayoutManager(geometry: baseGeometry)
        // The pages draw the floating pictures, all of each, wherever the text view redraws.
        layoutManager.drawsFloatsWithText = false
        layoutManager.outlinesKeptBlocks = true
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        textView = DocumentTextView(frame: .zero, textContainer: container)
        canvas = PageCanvasView(textView: textView)
        super.init()
        textView.delegate = self
        textView.editor = self
        render()
    }

    var selection: NSRange {
        get { textView.selectedRange() }
        set { textView.setSelectedRange(newValue) }
    }

    // MARK: - Rendering

    /// Whether hidden text is shown on the page, dotted underneath, as Word shows it with formatting marks.
    var showsHiddenText = false {
        didSet { if showsHiddenText != oldValue { render() } }
    }

    func refreshContext() {
        context = RenderContext(document: document, scheme: scheme, images: images)
        context.showsHiddenText = showsHiddenText
        // Tables and pictures fit whichever page they fall on.
        context.contentWidth = min(baseGeometry.contentWidth, layoutManager.geometry.narrowestWidth)
        context.contentHeight = min(baseGeometry.contentHeight, layoutManager.geometry.contentHeight)
        layoutManager.styles = document.styles
        layoutManager.scheme = scheme
    }

    /// Renders the whole document into the text, keeping the selection roughly where it was.
    func render() {
        textView.isEditable = document.allowsTyping
        refreshContext()
        let previous = selection
        let rendered = DocumentRenderer.render(document.body, context: context, finalSection: document.pageSetup)
        storage.setAttributedString(rendered.string)
        finalParagraph = rendered.finalParagraph
        trailingMarkers = rendered.trailingMarkers
        lastBody = document.body
        relayout()
        let location = min(previous.location, storage.length)
        selection = NSRange(location: location, length: min(previous.length, storage.length - location))
        selectionDidChange()
    }

    func relayout() {
        pageCount = NoteLayout.paginate(storage, document: document, context: &context,
                                        manager: layoutManager, container: container, estimate: pageCount)
        refreshCommentRanges()
        canvas.update(
            geometry: geometry, pages: pageCount,
            texts: WordDocumentHeaderFooter(
                document: document, layout: layoutManager, pages: pageCount
            ),
            context: context,
            notes: PageNotes(byPage: layoutManager.notesByPage, heights: layoutManager.noteHeights, tops: layoutManager.noteTops,
                             separators: layoutManager.separatorsByPage),
            floats: layoutManager.floatsByPage, lineNumbers: layoutManager.lineNumberMarks()
        )
    }

    /// Takes a document from the owner, rendering it if it is not the one the text already shows.
    func update(document new: WordDocument, scheme newScheme: ColorScheme) {
        guard new != document || newScheme != scheme else { return }
        let newGeometry = PageGeometry(setup: new.pageSetup, gap: PageCanvasView.pageGap)
        let needsRender = new.protection != document.protection || newScheme != scheme || newGeometry != baseGeometry || new.body != lastBody
            || new.styles != document.styles || new.numbering != document.numbering
        let marginsChanged = WordDocumentHeaderFooter(document: new) != WordDocumentHeaderFooter(document: document)
            || new.notes != document.notes
        if needsRender {
            // The document's own version wins over typing not yet handed over.
            syncTask?.cancel()
            syncTask = nil
        }
        document = new
        scheme = newScheme
        baseGeometry = newGeometry
        if needsRender {
            render()
        } else {
            refreshContext()
            if marginsChanged { relayout() }
            selectionDidChange()
        }
    }

    // MARK: - Handing changes over

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.sync(scope: .typing)
        }
    }

    /// Hands over typing that is still waiting.
    func flush() {
        guard syncTask != nil else { return }
        sync(scope: .typing)
    }

    func sync(scope: EditScope) {
        syncTask?.cancel()
        syncTask = nil
        let read = AttributedReader.blocks(from: storage, finalParagraph: finalParagraph, trailingMarkers: trailingMarkers)
        // Notes are numbered by where they are referred to; one gone or moved renumbers the rest.
        let references = NoteNumbering.references(in: read.blocks)
        let notesMoved = references != NoteNumbering.references(in: lastBody)
        if notesMoved {
            let referred = Set(references.map { "\($0.kind.rawValue):\($0.id)" })
            document.notes.removeAll { !referred.contains($0.key) }
        }
        document.body = read.blocks
        lastBody = read.blocks
        onChange?(document, scope)
        // Text typed beside a table, or rows taken out of one: the text no
        // longer looks like what it reads as, so show what it reads as.
        if read.needsRender || notesMoved { render() }
    }

    /// Hands over a change made to the document itself, rather than to the text.
    func commitDocument(scope: EditScope) {
        onChange?(document, scope)
        render()
    }

    /// After a command changed the text's model: restyle, renumber, lay out, hand over.
    func commit(restyling range: NSRange, scope: EditScope) {
        storage.beginEditing()
        let relabelled = DocumentRenderer.relabel(storage, finalParagraph: finalParagraph, context: context)
        DocumentRenderer.restyle(storage, paragraphsIn: range, finalParagraph: finalParagraph, context: context)
        for changed in relabelled {
            DocumentRenderer.restyle(storage, paragraphsIn: changed, finalParagraph: finalParagraph, context: context)
        }
        storage.endEditing()
        relayout()
        sync(scope: scope)
        selectionDidChange()
    }

    // MARK: - Text view

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
        // Only text changes come through the model: attributes are the editor's to set.
        guard let text else { return false }
        pendingInsertion = document.trackRevisions && !text.isEmpty
            ? NSRange(location: range.location, length: (text as NSString).length) : nil
        let replacement = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
        let string = storage.string as NSString

        // Backspace into a table's line from the paragraph after it picks out
        // the last row instead of merging the paragraph into the table.
        if replacement.isEmpty, range.length == 1, range.location < string.length,
           storage.attribute(.librettoBlock, at: range.location, effectiveRange: nil) != nil {
            selection = NSRange(location: max(0, range.location - 1), length: 1)
            return false
        }

        // While changes are tracked, what is taken out stays, marked deleted.
        if document.trackRevisions, range.length > 0, !textView.hasMarkedText() {
            trackedChange(in: range, replacement: replacement)
            return false
        }

        var target = range
        let paragraph = string.paragraphRange(for: NSRange(location: range.location, length: 0))
        // Typing on a table's line goes into the paragraph after the table.
        if !replacement.isEmpty, range.length == 0, isBlockLine(paragraph) {
            target = NSRange(location: NSMaxRange(paragraph), length: 0)
            if replacement == "\n" { return insertParagraph(at: target, copying: target.location) }
        }

        if replacement == "\n", range.length == 0 {
            return handleReturn(at: range, paragraph: paragraph)
        }
        // Find and Replace replaces text away from the selection, where the
        // typing attributes do not belong; the replacement looks like what it replaces.
        let isReplacingElsewhere = range.length > 0 && !replacement.isEmpty
            && range != selection && !textView.hasMarkedText()
        if target == range, replacement == text, !isReplacingElsewhere { return true }

        // Anything adjusted is inserted by hand, with the typing attributes.
        let attributes = typingAttributes(at: isReplacingElsewhere ? target.location + 1 : target.location)
        storage.replaceCharacters(in: target, with: NSAttributedString(string: replacement, attributes: attributes))
        selection = NSRange(location: target.location + (replacement as NSString).length, length: 0)
        textDidChange(touchingParagraphs: replacement.contains("\n") || storage.string.isEmpty)
        return false
    }

    /// Return: a new paragraph, in the style the current one says comes next,
    /// or, in an empty list item, the end of the list.
    private func handleReturn(at range: NSRange, paragraph: NSRange) -> Bool {
        let current = paragraphModel(for: paragraph)
        let resolved = document.styles.resolvedParagraphProperties(current.properties)
        let contentLength = paragraph.length - (hasMark(paragraph) ? 1 : 0)
        if contentLength == 0, Typography.listReference(resolved) != nil {
            toggleList(kindOf: resolved)
            return false
        }
        let atEnd = range.location == paragraph.location + contentLength
        let next = document.styles.styles[resolved.styleID ?? current.properties.styleID ?? ""]?.next
        guard atEnd, let next, next != (current.properties.styleID ?? document.styles.defaultParagraphStyleID) else {
            return true
        }
        // The new paragraph starts fresh in the next style.
        var fresh = Paragraph()
        fresh.properties.styleID = next == document.styles.defaultParagraphStyleID ? nil : next
        var attributes = DocumentRenderer.paragraphAttributes(fresh, label: nil, context: context)
        attributes.merge(DocumentRenderer.runAttributes(RunFormat(), hyperlink: nil, paragraph: fresh, context: context)) { _, run in run }
        let mark = hasMark(paragraph) ? NSMaxRange(paragraph) - 1 : nil
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: NSAttributedString(string: "\n", attributes: typingAttributes(at: range.location)))
        if let mark {
            // The old mark, one along now, ends the new paragraph.
            storage.setAttributes(attributes, range: NSRange(location: mark + 1, length: 1))
        } else {
            finalParagraph = fresh
        }
        storage.endEditing()
        selection = NSRange(location: range.location + 1, length: 0)
        textDidChange(touchingParagraphs: true)
        return false
    }

    private func insertParagraph(at range: NSRange, copying location: Int) -> Bool {
        storage.replaceCharacters(in: range, with: NSAttributedString(string: "\n", attributes: typingAttributes(at: location)))
        selection = NSRange(location: range.location, length: 0)
        textDidChange(touchingParagraphs: true)
        return false
    }

    func textDidChange(_ notification: Notification) {
        markPendingInsertion()
        textDidChange(touchingParagraphs: true)
    }

    /// AppKit puts typed text in with the typing attributes; while changes
    /// are tracked, what it put in is an insertion.
    private func markPendingInsertion() {
        guard let pending = pendingInsertion, let revision = insertionRevision else { return }
        pendingInsertion = nil
        let range = NSIntersectionRange(pending, NSRange(location: 0, length: storage.length))
        guard range.length > 0 else { return }
        storage.beginEditing()
        storage.enumerateAttribute(.librettoRun, in: range) { value, run, _ in
            let box = value as? RunBox
            guard box?.revision != revision else { return }
            storage.addAttribute(
                .librettoRun, value: RunBox(box?.format ?? RunFormat(), hyperlink: box?.hyperlink, revision: revision),
                range: run
            )
        }
        DocumentRenderer.restyle(storage, paragraphsIn: range, finalParagraph: finalParagraph, context: context)
        storage.endEditing()
    }

    func textDidChange(touchingParagraphs: Bool) {
        applyTypingFormat()
        if touchingParagraphs {
            let changed = DocumentRenderer.relabel(storage, finalParagraph: finalParagraph, context: context)
            for range in changed {
                DocumentRenderer.restyle(storage, paragraphsIn: range, finalParagraph: finalParagraph, context: context)
            }
            DocumentRenderer.respace(storage, around: textView.selectedRange(), finalParagraph: finalParagraph, styles: context.styles)
        }
        relayout()
        scheduleSync()
        selectionDidChange()
    }

    /// Gives text typed where formatting was chosen that formatting.
    private func applyTypingFormat() {
        guard let typing = typingFormat else { return }
        typingFormat = nil
        let inserted = storage.length - typing.length
        let current = selection
        guard inserted > 0, current.location == typing.location + inserted else { return }
        let range = NSRange(location: typing.location, length: inserted)
        storage.beginEditing()
        storage.enumerateAttribute(.librettoRun, in: range) { value, run, _ in
            let box = value as? RunBox
            storage.addAttribute(
                .librettoRun, value: RunBox(typing.format, hyperlink: box?.hyperlink, revision: box?.revision), range: run
            )
        }
        DocumentRenderer.restyle(storage, paragraphsIn: range, finalParagraph: finalParagraph, context: context)
        storage.endEditing()
        selection = current
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        selectionDidChange()
    }

    func selectionDidChange() {
        let current = selection
        if let typing = typingFormat, storage.length == typing.length,
           typing.location != current.location || current.length > 0 {
            typingFormat = nil
        }
        textView.typingAttributes = typingAttributes(at: current.location)
        publishSelection()
    }

    // MARK: - Reading the text's model

    func hasMark(_ paragraph: NSRange) -> Bool {
        paragraph.length > 0
            && (storage.string as NSString).character(at: NSMaxRange(paragraph) - 1) == TextCharacters.paragraphBreakUnit
    }

    func isBlockLine(_ paragraph: NSRange) -> Bool {
        hasMark(paragraph) && storage.attribute(.librettoBlock, at: NSMaxRange(paragraph) - 1, effectiveRange: nil) != nil
    }

    func paragraphModel(for range: NSRange) -> Paragraph {
        DocumentRenderer.paragraphBox(in: storage, paragraphRange: range)?.paragraph ?? finalParagraph
    }

    func paragraphRange(at location: Int) -> NSRange {
        (storage.string as NSString).paragraphRange(for: NSRange(location: min(location, storage.length), length: 0))
    }

    /// The run formatting text typed at `location` takes: whatever was
    /// chosen for it, else the text before it in the same paragraph, else
    /// the paragraph's mark, which looks like the paragraph's last text.
    func runBox(forTypingAt location: Int) -> RunBox {
        let revision = insertionRevision
        if let typing = typingFormat, typing.location == location {
            return RunBox(typing.format, hyperlink: nil, revision: revision)
        }
        let paragraph = paragraphRange(at: location)
        let string = storage.string as NSString
        func box(at index: Int) -> RunBox? {
            guard index >= paragraph.location, index < NSMaxRange(paragraph), index < string.length else { return nil }
            if storage.attribute(.attachment, at: index, effectiveRange: nil) is BlockAttachment { return nil }
            return storage.attribute(.librettoRun, at: index, effectiveRange: nil) as? RunBox
        }
        if let before = box(at: location - 1), string.character(at: location - 1) != TextCharacters.paragraphBreakUnit {
            // A link carries on only into text that is still inside it.
            let after = box(at: location)
            return RunBox(
                before.format, hyperlink: after?.hyperlink == before.hyperlink ? before.hyperlink : nil, revision: revision
            )
        }
        if let at = box(at: location) { return RunBox(at.format, hyperlink: nil, revision: revision) }
        return RunBox(RunFormat(), hyperlink: nil, revision: revision)
    }

    /// What text typed now is part of: an insertion, while changes are tracked.
    var insertionRevision: Revision? {
        document.trackRevisions ? Revision(kind: .insertion, author: Reviewer.name, date: revisionDate) : nil
    }

    func typingAttributes(at location: Int) -> [NSAttributedString.Key: Any] {
        let range = paragraphRange(at: location)
        let paragraph = isBlockLine(range) ? Paragraph() : paragraphModel(for: range)
        let label = range.length > 0
            ? storage.attribute(.librettoListLabel, at: range.location, effectiveRange: nil) as? ListLabelBox : nil
        let run = runBox(forTypingAt: location)
        var attributes = DocumentRenderer.paragraphAttributes(paragraph, label: label, context: context)
        attributes.merge(
            DocumentRenderer.runAttributes(
                run.format, hyperlink: run.hyperlink, revision: run.revision, paragraph: paragraph, context: context
            )
        ) { _, run in run }
        for key in librettoPositionalKeys { attributes[key] = nil }
        return attributes
    }

    func publishSelection() {
        let current = selection
        let range = paragraphRange(at: current.location)
        let paragraph = paragraphModel(for: range)
        let format: RunFormat = current.length == 0
            ? runBox(forTypingAt: current.location).format
            : (storage.attribute(.librettoRun, at: current.location, effectiveRange: nil) as? RunBox)?.format
                ?? RunFormat()
        let styles = document.styles
        let resolvedParagraph = styles.resolvedParagraphProperties(paragraph.properties)
        let run = styles.resolvedRunStyle(format.style, paragraphStyleID: paragraph.properties.styleID)

        var result = SelectionFormat()
        result.isBold = run.isBold ?? false
        result.isItalic = run.isItalic ?? false
        result.isUnderlined = run.underline ?? false
        result.isStruckThrough = run.isStruckThrough ?? false
        result.isHidden = run.isHidden ?? false
        result.verticalAlignment = run.verticalAlignment ?? .baseline
        result.fontSize = run.fontSize ?? 22
        result.fontName = run.fontName
        result.colorHex = run.colorHex
        result.highlight = run.highlight
        result.alignment = resolvedParagraph.alignment ?? .leading
        result.styleID = paragraph.properties.styleID ?? styles.defaultParagraphStyleID
        result.listKind = Typography.listReference(resolvedParagraph).flatMap { document.numbering.kind(of: $0.numberingID) }
        result.spacingBefore = resolvedParagraph.spacingBefore ?? 0
        result.spacingAfter = resolvedParagraph.spacingAfter ?? 0
        result.lineSpacing = resolvedParagraph.lineSpacing?.multiple ?? 1
        state.selectionFormat = result

        var table: Table.ID?
        if isBlockLine(range),
           let box = storage.attribute(.librettoBlock, at: NSMaxRange(range) - 1, effectiveRange: nil) as? BlockBox,
           case .table(let found) = box.block {
            table = found.id
        }
        state.selectedTableID = table
        state.isOnLink = selectedLink != nil
        state.isOnImage = selectedImage != nil
        state.isOnChange = revisionRange(around: current.location) != nil
        state.isTracking = document.trackRevisions
        publishSelectedComments()
    }

    // MARK: - Character formatting

    /// Changes the run formatting of the selection, or of what is typed next when nothing is selected.
    func editRuns(scope: EditScope = .formatting, _ change: (inout RunStyle, _ paragraphStyleID: String?) -> Void) {
        let current = selection
        if current.length == 0 {
            let paragraph = paragraphModel(for: paragraphRange(at: current.location))
            var format = runBox(forTypingAt: current.location).format
            change(&format.style, paragraph.properties.styleID)
            typingFormat = (format, current.location, storage.length)
            textView.typingAttributes = typingAttributes(at: current.location)
            publishSelection()
            return
        }
        storage.beginEditing()
        storage.enumerateAttribute(.librettoRun, in: current) { value, range, _ in
            if storage.attribute(.attachment, at: range.location, effectiveRange: nil) is BlockAttachment { return }
            let box = value as? RunBox
            var format = box?.format ?? RunFormat()
            let paragraph = paragraphModel(for: paragraphRange(at: range.location))
            change(&format.style, paragraph.properties.styleID)
            storage.addAttribute(
                .librettoRun, value: RunBox(format, hyperlink: box?.hyperlink, revision: box?.revision), range: range
            )
        }
        storage.endEditing()
        commit(restyling: current, scope: scope)
    }

    /// Sets an on/off property, leaving it to the style where the style already says the same.
    private func setFlag(_ key: WritableKeyPath<RunStyle, Bool?>, to value: Bool) {
        let styles = document.styles
        editRuns { style, paragraphStyleID in
            var probe = style
            probe[keyPath: key] = nil
            let inherited = styles.resolvedRunStyle(probe, paragraphStyleID: paragraphStyleID)[keyPath: key] ?? false
            style[keyPath: key] = inherited == value ? nil : value
        }
    }

    func toggleBold() { setFlag(\.isBold, to: !state.selectionFormat.isBold) }
    func toggleItalic() { setFlag(\.isItalic, to: !state.selectionFormat.isItalic) }
    func toggleUnderline() { setFlag(\.underline, to: !state.selectionFormat.isUnderlined) }
    func toggleStrikethrough() { setFlag(\.isStruckThrough, to: !state.selectionFormat.isStruckThrough) }
    func toggleHidden() { setFlag(\.isHidden, to: !state.selectionFormat.isHidden) }

    func toggleVerticalAlignment(_ position: RunStyle.VerticalPosition) {
        let isOn = state.selectionFormat.verticalAlignment == position
        editRuns { style, _ in style.verticalAlignment = isOn ? nil : position }
    }

    /// Steps the font size, in points.
    func adjustFontSize(by points: Int) {
        let styles = document.styles
        editRuns { style, paragraphStyleID in
            let current = styles.resolvedRunStyle(style, paragraphStyleID: paragraphStyleID).fontSize ?? 22
            style.fontSize = min(3276, max(2, current + points * 2))
        }
    }

    /// Sets the font size, in points.
    func setFontSize(_ points: Double) {
        let halfPoints = min(3276, max(2, Int((points * 2).rounded())))
        editRuns { style, _ in style.fontSize = halfPoints }
    }

    /// Sets the font family, or one of the theme's by its `+minor` or `+major` stand-in.
    func setFont(_ name: String?) {
        editRuns { style, _ in style.setFont(name) }
    }

    /// A change from the Fonts window or the Font menu, made to each run's own
    /// font, as a text view makes it: whatever of the family, size and traits
    /// the change touched, each run keeping the rest.
    func convertFonts(_ convert: (NSFont) -> NSFont) {
        let styles = document.styles
        editRuns { style, paragraphStyleID in
            let current = panelFont(for: styles.resolvedRunStyle(style, paragraphStyleID: paragraphStyleID))
            let converted = convert(current)
            if let family = converted.familyName, family != current.familyName { style.setFont(family) }
            if abs(converted.pointSize - current.pointSize) > 0.01 {
                style.fontSize = min(3276, max(2, Int((converted.pointSize * 2).rounded())))
            }
            let before = current.fontDescriptor.symbolicTraits
            let after = converted.fontDescriptor.symbolicTraits
            if before.contains(.bold) != after.contains(.bold) { style.isBold = after.contains(.bold) }
            if before.contains(.italic) != after.contains(.italic) { style.isItalic = after.contains(.italic) }
        }
    }

    /// The selection's runs, resolved through their styles, in order; with
    /// nothing selected, the formatting of what is typed next.
    func selectedRunStyles() -> [RunStyle] {
        let current = selection
        let styles = document.styles
        func resolved(_ format: RunFormat, at location: Int) -> RunStyle {
            let paragraph = paragraphModel(for: paragraphRange(at: location))
            return styles.resolvedRunStyle(format.style, paragraphStyleID: paragraph.properties.styleID)
        }
        guard current.length > 0 else {
            return [resolved(runBox(forTypingAt: current.location).format, at: current.location)]
        }
        var runs: [RunStyle] = []
        storage.enumerateAttribute(.librettoRun, in: current) { value, range, _ in
            if storage.attribute(.attachment, at: range.location, effectiveRange: nil) is BlockAttachment { return }
            runs.append(resolved((value as? RunBox)?.format ?? RunFormat(), at: range.location))
        }
        return runs
    }

    /// A run's font as the Fonts window sees it: at its own size, before a raised or lowered run shrinks it.
    func panelFont(for resolved: RunStyle) -> NSFont {
        var style = resolved
        style.verticalAlignment = nil
        return Typography.font(for: style, styles: document.styles)
    }

    /// A change from the Fonts window's toolbar — underline, strikethrough,
    /// text colour — made to each run, touching only what the change touched.
    func convertAttributes(_ convert: ([String: Any]) -> [String: Any]) {
        let styles = document.styles
        let colorKey = NSAttributedString.Key.foregroundColor.rawValue
        editRuns { style, paragraphStyleID in
            let resolved = styles.resolvedRunStyle(style, paragraphStyleID: paragraphStyleID)
            let before = panelAttributes(for: resolved)
            let after = convert(before)
            func isOn(_ key: NSAttributedString.Key) -> Bool { (after[key.rawValue] as? Int ?? 0) != 0 }
            if isOn(.underlineStyle) != (resolved.underline == true) { style.underline = isOn(.underlineStyle) }
            if isOn(.strikethroughStyle) != (resolved.isStruckThrough == true) {
                style.isStruckThrough = isOn(.strikethroughStyle)
            }
            if let color = (after[colorKey] as? NSColor)?.rgbHex, color != (before[colorKey] as? NSColor)?.rgbHex {
                style.colorHex = color
            }
        }
    }

    /// A run's underline, strikethrough and colour as the Fonts window shows them:
    /// the model's, not the text's, which shows revisions and suits the appearance.
    func panelAttributes(for resolved: RunStyle) -> [String: Any] {
        var attributes: [String: Any] = [
            NSAttributedString.Key.foregroundColor.rawValue: resolved.colorHex.flatMap { NSColor(hex: $0) } ?? NSColor.black,
        ]
        if resolved.underline == true {
            attributes[NSAttributedString.Key.underlineStyle.rawValue] = NSUnderlineStyle.single.rawValue
        }
        if resolved.isStruckThrough == true {
            attributes[NSAttributedString.Key.strikethroughStyle.rawValue] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    func setTextColor(_ hex: String?) {
        editRuns(scope: .textColor) { style, _ in style.colorHex = hex.map { String($0.suffix(6)).uppercased() } }
    }

    func setHighlight(_ name: String?) {
        editRuns { style, _ in style.highlight = name }
    }

    func clearFormatting() {
        editRuns { style, _ in style = RunStyle() }
    }

    // MARK: - Paragraph formatting

    /// Changes the properties of every paragraph the selection touches.
    func editParagraphs(scope: EditScope = .formatting, _ change: (inout ParagraphProperties) -> Void) {
        let current = selection
        let string = storage.string as NSString
        var location = current.location
        storage.beginEditing()
        repeat {
            let range = paragraphRange(at: location)
            defer { location = NSMaxRange(range) == location ? location + 1 : NSMaxRange(range) }
            guard !isBlockLine(range) else { continue }
            var paragraph = paragraphModel(for: range)
            change(&paragraph.properties)
            if range.length > 0 {
                storage.addAttribute(.librettoParagraph, value: ParagraphBox(paragraph), range: range)
            }
            if !hasMark(range) { finalParagraph = paragraph }
        } while location < NSMaxRange(current) && location < string.length
        storage.endEditing()
        commit(restyling: current, scope: scope)
    }

    func applyParagraphStyle(_ choice: ParagraphStyleChoice) {
        let id = document.styles.ensureStyle(choice)
        refreshContext()
        applyParagraphStyle(id: id)
    }

    /// Puts the selected paragraphs in a style of the document's, by ID.
    func applyParagraphStyle(id: String) {
        let isDefault = id == document.styles.defaultParagraphStyleID
        editParagraphs(scope: .paragraphStyle) { $0.styleID = isDefault ? nil : id }
    }

    func setAlignment(_ alignment: ParagraphAlignment) {
        editParagraphs { $0.alignment = alignment }
    }

    /// Spacing in twentieths of a point, and line spacing as a multiple of single.
    func setSpacing(before: Int? = nil, after: Int? = nil, lineMultiple: Double? = nil) {
        editParagraphs { properties in
            if let before { properties.spacingBefore = before }
            if let after { properties.spacingAfter = after }
            if let lineMultiple { properties.lineSpacing = LineSpacing(line: Int(lineMultiple * 240), rule: .auto) }
        }
    }

    func toggleList(_ kind: ListKind) {
        let isOn = state.selectionFormat.listKind == kind
        let styles = document.styles
        var numberingID = 0
        if !isOn {
            numberingID = neighbouringList(of: kind) ?? document.numbering.numberingID(for: kind)
            refreshContext()
        }
        editParagraphs(scope: .list) { properties in
            if isOn {
                var probe = properties
                probe.list = nil
                let styleHasList = Typography.listReference(styles.resolvedParagraphProperties(probe)) != nil
                properties.list = styleHasList ? ListReference(numberingID: 0, level: 0) : nil
            } else {
                properties.list = ListReference(numberingID: numberingID, level: properties.list?.level ?? 0)
            }
        }
    }

    /// Takes the selected paragraphs out of whatever list they are in.
    func removeList() {
        guard let kind = state.selectionFormat.listKind else { return }
        toggleList(kind)
    }

    private func toggleList(kindOf resolved: ParagraphProperties) {
        guard let list = Typography.listReference(resolved), let kind = document.numbering.kind(of: list.numberingID)
        else { return }
        toggleList(kind)
    }

    /// The list the paragraph before the selection is in, if it is of this
    /// kind, so a new item carries on its numbering.
    private func neighbouringList(of kind: ListKind) -> Int? {
        let start = paragraphRange(at: selection.location).location
        guard start > 0 else { return nil }
        let previous = paragraphModel(for: paragraphRange(at: start - 1))
        let resolved = document.styles.resolvedParagraphProperties(previous.properties)
        guard let list = Typography.listReference(resolved), document.numbering.kind(of: list.numberingID) == kind
        else { return nil }
        return list.numberingID
    }

    func indent(by step: Int) {
        let styles = document.styles
        editParagraphs { properties in
            let resolved = styles.resolvedParagraphProperties(properties)
            if let list = Typography.listReference(resolved) {
                properties.list = ListReference(numberingID: list.numberingID, level: min(8, max(0, list.level + step)))
            } else {
                properties.indentLeft = max(0, (properties.indentLeft ?? resolved.indentLeft ?? 0) + step * 720)
            }
        }
    }

    // MARK: - Inserting

    func insert(_ text: NSAttributedString, at range: NSRange, selecting location: Int) {
        storage.replaceCharacters(in: range, with: text)
        selection = NSRange(location: min(location, storage.length), length: 0)
        storage.beginEditing()
        let changed = DocumentRenderer.relabel(storage, finalParagraph: finalParagraph, context: context)
        for range in changed {
            DocumentRenderer.restyle(storage, paragraphsIn: range, finalParagraph: finalParagraph, context: context)
        }
        storage.endEditing()
        relayout()
        sync(scope: .insertion)
        selectionDidChange()
    }

    func insertPageBreak() {
        let current = selection
        let text = NSAttributedString(string: TextCharacters.pageBreak, attributes: typingAttributes(at: current.location))
        insert(text, at: current, selecting: current.location + 1)
    }

    func insertTable(rows: Int, columns: Int) {
        let tableContext = layoutManager.tableContext(at: selection.location, from: context)
        let columnWidth = Int(tableContext.contentWidth * 20) / max(1, columns)
        let table = Table(
            rows: (0..<rows).map { _ in
                TableRow(cells: (0..<columns).map { _ in TableCell(blocks: [.paragraph(Paragraph())]) })
            },
            gridColumns: Array(repeating: columnWidth, count: columns), preservedPropertiesXML: nil,
            styleID: nil, hasBorders: true
        )
        let block = DocumentRenderer.renderBlock(.table(table), context: tableContext, onPage: true)
        let paragraph = paragraphRange(at: selection.location)
        let isEmpty = paragraph.length == (hasMark(paragraph) ? 1 : 0)
        if isEmpty, hasMark(paragraph) {
            // An empty paragraph makes way for the table.
            insert(block, at: NSRange(location: paragraph.location, length: 0), selecting: paragraph.location + block.length)
        } else if hasMark(paragraph) {
            let end = NSMaxRange(paragraph)
            insert(block, at: NSRange(location: end, length: 0), selecting: end + block.length)
        } else {
            // The last paragraph has no mark to put the table after; give it one.
            let output = NSMutableAttributedString(string: "\n", attributes: typingAttributes(at: NSMaxRange(paragraph)))
            output.append(block)
            insert(output, at: NSRange(location: NSMaxRange(paragraph), length: 0), selecting: NSMaxRange(paragraph) + output.length)
        }
    }

    func insertImage(_ data: Data) {
        guard let image = NSImage(data: data) else { return }
        var payload = data
        var fileExtension = "png"
        var contentType = "image/png"
        if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            fileExtension = "jpeg"
            contentType = "image/jpeg"
        } else if !data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            // Word reads PNG and JPEG everywhere; anything else is converted.
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return }
            payload = jpeg
            fileExtension = "jpeg"
            contentType = "image/jpeg"
        }
        let id = document.package.unusedRelationshipID()
        document.package.addedMedia[id] = DocumentPackage.AddedMedia(
            path: "word/media/libretto-\(UUID().uuidString.lowercased()).\(fileExtension)", data: payload,
            fileExtension: fileExtension, contentType: contentType
        )
        refreshContext()
        let scale = min(1, context.contentWidth / max(image.size.width, 1))
        let picture = InlineImage(
            relationshipID: id, width: image.size.width * scale, height: image.size.height * scale, xml: nil
        )
        let current = selection
        let run = runBox(forTypingAt: current.location)
        let inline = Inline(.image(picture), format: run.format)
        var attributes = typingAttributes(at: current.location)
        attributes[.attachment] = DocumentRenderer.imageAttachment(picture, inline: inline, context: context)
        insert(
            NSAttributedString(string: TextCharacters.attachment, attributes: attributes),
            at: current, selecting: current.location + 1
        )
    }

    /// The picture at the selection: the one selected, or the one just before the caret.
    var selectedImage: (attachment: ImageAttachment, range: NSRange)? {
        let current = selection
        for index in [current.location, current.location - 1] where index >= 0 && index < storage.length {
            if let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? ImageAttachment,
               current.length <= 1 {
                return (attachment, NSRange(location: index, length: 1))
            }
        }
        return nil
    }

    // MARK: - Links

    /// The link at the selection, and the whole of the text it covers.
    var selectedLink: (link: Hyperlink, range: NSRange)? {
        let current = selection
        let paragraph = paragraphRange(at: current.location)
        // At a link's end, the caret is still in it.
        for index in [current.location, current.location - 1]
        where index >= paragraph.location && index < NSMaxRange(paragraph) && index < storage.length {
            guard let link = (storage.attribute(.librettoRun, at: index, effectiveRange: nil) as? RunBox)?.hyperlink
            else { continue }
            var start = index
            var end = index + 1
            func linked(_ location: Int) -> Bool {
                (storage.attribute(.librettoRun, at: location, effectiveRange: nil) as? RunBox)?.hyperlink == link
            }
            while start > paragraph.location, linked(start - 1) { start -= 1 }
            while end < NSMaxRange(paragraph), linked(end) { end += 1 }
            return (link, NSRange(location: start, length: end - start))
        }
        return nil
    }

    /// What the link sheet starts with: the link being edited, if any, and the text it would cover.
    var linkContext: (link: Hyperlink?, text: String) {
        let string = storage.string as NSString
        if let (link, range) = selectedLink { return (link, string.substring(with: range)) }
        let text = string.substring(with: selection).components(separatedBy: .newlines).first ?? ""
        return (nil, text)
    }

    /// An address as typed, as the link Word reads: a bookmark for `#name`,
    /// mail for an address with `@`, the web for the rest.
    static func linkTarget(_ address: String) -> (url: String?, anchor: String?) {
        let trimmed = address.trimmed
        if trimmed.hasPrefix("#") { return (nil, String(trimmed.dropFirst())) }
        if trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression) != nil { return (trimmed, nil) }
        if trimmed.contains("@"), !trimmed.contains("/") { return ("mailto:" + trimmed, nil) }
        return ("https://" + trimmed, nil)
    }

    /// Links the selection, or the link it is in, to `address`, showing
    /// `text`; with nothing selected, inserts `text` as a link.
    func makeLink(address: String, text: String) {
        let target = Self.linkTarget(address)
        var hyperlink: Hyperlink
        if let anchor = target.anchor {
            hyperlink = Hyperlink(
                relationshipID: nil, anchor: anchor, url: nil,
                attributesXML: " w:anchor=\"\(XMLLite.escape(anchor))\" w:history=\"1\""
            )
        } else {
            let address = target.url ?? ""
            let id = document.package.unusedRelationshipID()
            document.package.addedLinks[id] = address
            hyperlink = Hyperlink(
                relationshipID: id, anchor: nil, url: URL(string: address),
                attributesXML: " r:id=\"\(id)\" w:history=\"1\""
            )
        }
        refreshContext()
        let linkStyle = document.styles.styles.values.first { $0.kind == .character && $0.name == "Hyperlink" }?.id
        func linked(_ format: RunFormat) -> RunFormat {
            var format = format
            if let linkStyle { format.style.characterStyleID = linkStyle }
            return format
        }

        var range = selectedLink?.range ?? selection
        let shown = text.isEmpty ? address.trimmed : text
        let current = (storage.string as NSString).substring(with: range)
        if range.length == 0 || (shown != current && !shown.contains("\n")) {
            // New text for the link, looking like the text it replaces or follows.
            var attributes = typingAttributes(at: range.length > 0 ? range.location + 1 : range.location)
            let run = (attributes[.librettoRun] as? RunBox)?.format ?? RunFormat()
            attributes[.librettoRun] = RunBox(linked(run), hyperlink: hyperlink, revision: insertionRevision)
            storage.replaceCharacters(in: range, with: NSAttributedString(string: shown, attributes: attributes))
            range = NSRange(location: range.location, length: (shown as NSString).length)
        } else {
            storage.beginEditing()
            storage.enumerateAttribute(.librettoRun, in: range) { value, run, _ in
                if storage.attribute(.attachment, at: run.location, effectiveRange: nil) is BlockAttachment { return }
                let box = value as? RunBox
                storage.addAttribute(
                    .librettoRun, value: RunBox(linked(box?.format ?? RunFormat()), hyperlink: hyperlink, revision: box?.revision),
                    range: run
                )
            }
            storage.endEditing()
        }
        selection = NSRange(location: NSMaxRange(range), length: 0)
        commit(restyling: range, scope: .formatting)
    }

    /// Unlinks the link at the selection, leaving its text.
    func removeLink() {
        guard let (link, range) = selectedLink else { return }
        storage.beginEditing()
        storage.enumerateAttribute(.librettoRun, in: range) { value, run, _ in
            guard let box = value as? RunBox, box.hyperlink == link else { return }
            var format = box.format
            if let style = format.style.characterStyleID,
               document.styles.styles[style]?.name == "Hyperlink" { format.style.characterStyleID = nil }
            storage.addAttribute(.librettoRun, value: RunBox(format, hyperlink: nil, revision: box.revision), range: run)
        }
        storage.endEditing()
        commit(restyling: range, scope: .formatting)
    }

    // MARK: - Tables

    /// The text range of a block's line, mark included.
    func lineRange(ofBlock id: UUID) -> NSRange? {
        var found: NSRange?
        storage.enumerateAttribute(.librettoBlock, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            guard let box = value as? BlockBox, box.block.id == id else { return }
            found = paragraphRange(at: range.location)
            stop.pointee = true
        }
        return found
    }

    var selectedTable: Table? {
        guard let id = state.selectedTableID, let range = lineRange(ofBlock: id),
              let box = storage.attribute(.librettoBlock, at: NSMaxRange(range) - 1, effectiveRange: nil) as? BlockBox,
              case .table(let table) = box.block else { return nil }
        return table
    }

    func replaceTable(_ table: Table) {
        guard let range = lineRange(ofBlock: table.id) else { return }
        let current = selection
        let tableContext = layoutManager.tableContext(at: range.location, from: context)
        let rendered = DocumentRenderer.renderBlock(.table(table), context: tableContext, onPage: true)
        storage.replaceCharacters(in: range, with: rendered)
        selection = NSRange(location: min(current.location, range.location + rendered.length - 1), length: 0)
        relayout()
        sync(scope: .table)
        selectionDidChange()
    }

    func deleteSelectedTable() {
        guard let id = state.selectedTableID, let range = lineRange(ofBlock: id) else { return }
        storage.replaceCharacters(in: range, with: NSAttributedString())
        selection = NSRange(location: min(range.location, storage.length), length: 0)
        relayout()
        sync(scope: .table)
        selectionDidChange()
    }

    // MARK: - Sections

    /// The section the selection is in: where it is among the document's,
    /// its page setup, and whether it is the last, whose setup is the document's own.
    var currentSection: (index: Int, setup: PageSetup, isLast: Bool) {
        let spans = SectionLayout.spans(in: storage, final: document.pageSetup)
        let location = selection.location
        let index = spans.firstIndex { location <= $0.end } ?? spans.count - 1
        return (index, spans[index].setup, index == spans.count - 1)
    }

    /// Changes the page setup of the section the selection is in.
    func updateSection(_ change: (inout PageSetup) -> Void) {
        flush()
        let spans = SectionLayout.spans(in: storage, final: document.pageSetup)
        let index = currentSection.index
        guard spans.indices.contains(index) else { return }
        if index == spans.count - 1 {
            change(&document.pageSetup)
            commitDocument(scope: .pageSetup)
            return
        }
        // The section's own setup rides on the paragraph whose mark is its break.
        let range = paragraphRange(at: spans[index].end)
        var paragraph = paragraphModel(for: range)
        guard var section = paragraph.section else { return }
        change(&section)
        paragraph.section = section
        storage.addAttribute(.librettoParagraph, value: ParagraphBox(paragraph), range: range)
        commit(restyling: range, scope: .pageSetup)
    }
}

extension ParagraphAlignment {
    var textAlignment: NSTextAlignment {
        switch self {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        case .justified: return .justified
        }
    }
}
