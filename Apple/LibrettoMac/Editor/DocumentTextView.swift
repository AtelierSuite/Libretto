import AppKit
import LibrettoEngine

/// The text view the pages show. Its own undo is off: every change goes
/// through the document's history instead, as a snapshot of the document.
/// The formatting commands AppKit sends it — Bold, the Fonts window, the
/// Colours window, alignment — change the model, by way of the editor.
final class DocumentTextView: NSTextView {
    weak var editor: PageEditor?
    /// Set while the Colours window is shown the selection's colour, which it sends straight back.
    private var isUpdatingPanels = false

    override init(frame: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        allowsUndo = false
        isRichText = true
        importsGraphics = false
        usesFontPanel = true
        usesRuler = false
        isRulerVisible = false
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        smartInsertDeleteEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        allowsImageEditing = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        setAccessibilityIdentifier("documentText")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // A drop cap set in the margin is drawn beside the text, outside it.
    override var clipsToBounds: Bool {
        get { false }
        set { super.clipsToBounds = newValue }
    }

    override func characterIndexForInsertion(at point: NSPoint) -> Int {
        if let row = editor?.layoutManager.placedFloats.last(where: { $0.isTableRow && $0.contains(point) }) {
            return row.location
        }
        return editor?.layoutManager.verticalInsertionIndex(at: point) ?? super.characterIndexForInsertion(at: point)
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: editor?.layoutManager.verticalRect(rect) ?? rect, color: color, turnedOn: flag)
    }

    // MARK: - Pasting

    /// Text comes in as plain text, in the formatting where it lands; a picture comes in as a picture.
    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if pasteboard.string(forType: .string) == nil,
           let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            editor?.insertImage(data)
            return
        }
        pasteAsPlainText(sender)
    }

    /// AppKit's own plain-text paste puts nothing in this text view, so the
    /// pasteboard's string goes in the way typing does, through the editor.
    override func pasteAsPlainText(_ sender: Any?) {
        guard let string = NSPasteboard.general.string(forType: .string), !string.isEmpty else { return }
        insertText(string, replacementRange: selectedRange())
    }

    override func pasteAsRichText(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    // MARK: - Character formatting

    @objc func toggleBold(_ sender: Any?) { editor?.toggleBold() }
    @objc func toggleItalic(_ sender: Any?) { editor?.toggleItalic() }
    @objc func toggleStrikethrough(_ sender: Any?) { editor?.toggleStrikethrough() }
    @objc func toggleHidden(_ sender: Any?) { editor?.toggleHidden() }
    @objc func toggleHiddenText(_ sender: Any?) { editor?.showsHiddenText.toggle() }
    override func underline(_ sender: Any?) { editor?.toggleUnderline() }
    override func superscript(_ sender: Any?) { editor?.toggleVerticalAlignment(.superscript) }
    override func `subscript`(_ sender: Any?) { editor?.toggleVerticalAlignment(.subscript) }
    override func unscript(_ sender: Any?) {
        guard let editor, editor.state.selectionFormat.verticalAlignment != .baseline else { return }
        editor.toggleVerticalAlignment(editor.state.selectionFormat.verticalAlignment)
    }

    @objc func makeTextBigger(_ sender: Any?) { editor?.adjustFontSize(by: 1) }
    @objc func makeTextSmaller(_ sender: Any?) { editor?.adjustFontSize(by: -1) }
    @objc func clearFormatting(_ sender: Any?) { editor?.clearFormatting() }

    /// A font picked in the Fonts window or one of its favourites, or a size
    /// or trait from the Font menu, applied to each run's own font.
    override func changeFont(_ sender: Any?) {
        guard let manager = sender as? NSFontManager else { return }
        editor?.convertFonts { manager.convert($0) }
    }

    /// Underline, strikethrough or a text colour from the Fonts window's toolbar.
    override func changeAttributes(_ sender: Any?) {
        guard let manager = sender as? NSFontManager else { return }
        editor?.convertAttributes { manager.convertAttributes($0) }
    }

    /// A colour picked in the Colours window colours the text.
    override func changeColor(_ sender: Any?) {
        guard !isUpdatingPanels, let panel = sender as? NSColorPanel else { return }
        editor?.setTextColor(panel.color.rgbHex)
    }

    /// The Fonts and Colours windows show the selection's formatting as the
    /// model has it, not as the text draws it — which marks revisions and
    /// suits the colours to the appearance — so that sending it back changes nothing.
    override func updateFontPanel() {
        guard let editor else { return super.updateFontPanel() }
        guard window?.firstResponder === self else { return }
        let runs = editor.selectedRunStyles()
        guard let first = runs.first else { return }
        let manager = NSFontManager.shared
        let fonts = runs.map(editor.panelFont(for:))
        manager.setSelectedFont(fonts[0], isMultiple: fonts.contains { $0 != fonts[0] })
        let attributes = editor.panelAttributes(for: first)
        let isMixed = runs.contains {
            $0.underline != first.underline || $0.isStruckThrough != first.isStruckThrough || $0.colorHex != first.colorHex
        }
        manager.setSelectedAttributes(attributes, isMultiple: isMixed)
        if NSColorPanel.sharedColorPanelExists, let color = attributes[NSAttributedString.Key.foregroundColor.rawValue] as? NSColor {
            isUpdatingPanels = true
            defer { isUpdatingPanels = false }
            NSColorPanel.shared.color = color
        }
    }

    // MARK: - Paragraph formatting

    override func alignLeft(_ sender: Any?) { editor?.setAlignment(.leading) }
    override func alignCenter(_ sender: Any?) { editor?.setAlignment(.center) }
    override func alignRight(_ sender: Any?) { editor?.setAlignment(.trailing) }
    override func alignJustified(_ sender: Any?) { editor?.setAlignment(.justified) }
    @objc func toggleBulletedList(_ sender: Any?) { editor?.toggleList(.bulleted) }
    @objc func toggleNumberedList(_ sender: Any?) { editor?.toggleList(.numbered) }
    @objc func increaseIndent(_ sender: Any?) { editor?.indent(by: 1) }
    @objc func decreaseIndent(_ sender: Any?) { editor?.indent(by: -1) }

    @objc func applyParagraphStyle(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let choice = item.representedObject as? String else { return }
        if let builtIn = ParagraphStyleChoice(rawValue: choice) {
            editor?.applyParagraphStyle(builtIn)
        } else {
            editor?.applyParagraphStyle(id: choice)
        }
    }

    // MARK: - Inserting

    @objc func insertPageBreak(_ sender: Any?) { editor?.insertPageBreak() }

    // MARK: - Reviewing

    @objc func toggleTrackChanges(_ sender: Any?) {
        guard let editor else { return }
        editor.setTracking(!editor.document.trackRevisions)
    }

    @objc func acceptChange(_ sender: Any?) { editor?.resolveChange(accept: true) }
    @objc func rejectChange(_ sender: Any?) { editor?.resolveChange(accept: false) }
    @objc func acceptAllChanges(_ sender: Any?) { editor?.resolveAllChanges(accept: true) }
    @objc func rejectAllChanges(_ sender: Any?) { editor?.resolveAllChanges(accept: false) }
    @objc func selectNextChange(_ sender: Any?) { editor?.selectChange(forward: true) }
    @objc func selectPreviousChange(_ sender: Any?) { editor?.selectChange(forward: false) }
    @objc func followLink(_ sender: Any?) {
        guard let editor, let link = editor.selectedLink?.link else { return }
        if let url = link.url {
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return
        }
        guard let anchor = link.anchor else { return }
        let ranges = BookmarkAnchors.ranges(in: editor.storage, trailing: editor.trailingMarkers)
        guard let range = BookmarkAnchors.destination(anchor, in: ranges) else { NSSound.beep(); return }
        editor.selection = range
        editor.selectionDidChange()
        scrollRangeToVisible(range)
    }

    @objc func removeLink(_ sender: Any?) { editor?.removeLink() }

    // MARK: - Menus

    override func menu(for event: NSEvent) -> NSMenu? { super.menu(for: event)?.inAppAppearance() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let editor else { return super.validateMenuItem(item) }
        let format = editor.state.selectionFormat
        switch item.action {
        case #selector(toggleBold(_:)): item.state = format.isBold ? .on : .off
        case #selector(toggleItalic(_:)): item.state = format.isItalic ? .on : .off
        case #selector(underline(_:)): item.state = format.isUnderlined ? .on : .off
        case #selector(toggleStrikethrough(_:)): item.state = format.isStruckThrough ? .on : .off
        case #selector(toggleHidden(_:)): item.state = format.isHidden ? .on : .off
        case #selector(toggleHiddenText(_:)): item.state = editor.showsHiddenText ? .on : .off
        case #selector(superscript(_:)): item.state = format.verticalAlignment == .superscript ? .on : .off
        case #selector(`subscript`(_:)): item.state = format.verticalAlignment == .subscript ? .on : .off
        case #selector(alignLeft(_:)): item.state = format.alignment == .leading ? .on : .off
        case #selector(alignCenter(_:)): item.state = format.alignment == .center ? .on : .off
        case #selector(alignRight(_:)): item.state = format.alignment == .trailing ? .on : .off
        case #selector(alignJustified(_:)): item.state = format.alignment == .justified ? .on : .off
        case #selector(toggleBulletedList(_:)): item.state = format.listKind == .bulleted ? .on : .off
        case #selector(toggleNumberedList(_:)): item.state = format.listKind == .numbered ? .on : .off
        case #selector(toggleTrackChanges(_:)): item.state = editor.document.trackRevisions ? .on : .off
        case #selector(acceptChange(_:)), #selector(rejectChange(_:)):
            return editor.state.isOnChange || selectedRange().length > 0
        case #selector(followLink(_:)), #selector(removeLink(_:)): return editor.state.isOnLink
        case #selector(applyParagraphStyle(_:)):
            let id = item.representedObject as? String
            let styleID = ParagraphStyleChoice(rawValue: id ?? "").flatMap { editor.document.styles.styleID(for: $0) } ?? id
            item.state = styleID == format.styleID ? .on : .off
        default: break
        }
        return super.validateMenuItem(item)
    }
}

extension NSColor {
    /// Six-digit RGB, as OOXML writes a colour.
    var rgbHex: String? {
        guard let rgb = usingColorSpace(.sRGB) else { return nil }
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { String(format: "%02X", Int((max(0, min(1, $0)) * 255).rounded())) }
            .joined()
    }
}
