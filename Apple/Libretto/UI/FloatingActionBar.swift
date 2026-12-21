import LibrettoEngine
import SwiftUI

/// The Liquid Glass bar that floats over the pages, keeping the common
/// formatting and insertion actions within thumb reach.
struct FloatingActionBar: View {
    @Bindable var state: EditorState
    /// Lets the panels this bar opens zoom out of the button that opened them.
    var namespace: Namespace.ID

    private static let selectionActionsID = "selectionActions"

    private var format: SelectionFormat { state.selectionFormat }
    private var controller: DocumentTextController? { state.controller }

    var body: some View {
        // The full set of groups is wider than an iPhone, so the bar scrolls
        // sideways rather than clipping its end groups.
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        group {
                            styleMenu
                            action("bold", isOn: format.isBold, label: "Toolbar.Bold") { controller?.toggleBold() }
                            action("italic", isOn: format.isItalic, label: "Toolbar.Italic") {
                                controller?.toggleItalic()
                            }
                            action("underline", isOn: format.isUnderlined, label: "Toolbar.Underline") {
                                controller?.toggleUnderline()
                            }
                            panelAction("paintpalette", label: "ActionBar.Format", panel: .format)
                        }

                        group {
                            action(format.alignment.symbolName, isOn: false, label: "ActionBar.Alignment") {
                                controller?.cycleAlignment()
                            }
                            action("list.bullet", isOn: format.listKind == .bulleted, label: "ActionBar.Bullets") {
                                controller?.toggleList(.bulleted)
                            }
                            action("list.number", isOn: format.listKind == .numbered, label: "ActionBar.Numbering") {
                                controller?.toggleList(.numbered)
                            }
                            panelAction("paragraphsign", label: "ActionBar.Paragraph", panel: .paragraph)
                        }

                        group {
                            insertMenu
                            panelAction("doc.badge.gearshape", label: "ActionBar.PageSetup", panel: .pageSetup)
                            // Lit while changes are tracked, so it is never forgotten that they are.
                            if state.isTracking {
                                action("pencil.and.list.clipboard", isOn: true, label: "Toolbar.Review") {
                                    state.presentedPanel = .review
                                }
                                .matchedTransitionSource(id: EditorPanel.review, in: namespace)
                                .accessibilityIdentifier("trackingOn")
                            }
                        }

                        if state.selectedTableID != nil {
                            tableGroup.id(Self.selectionActionsID)
                        } else if state.isOnImage {
                            pictureGroup.id(Self.selectionActionsID)
                        } else if state.isOnEquation {
                            group {
                                panelAction("function", label: "ActionBar.EditEquation", panel: .equation)
                                    .accessibilityIdentifier("editEquation")
                            }
                            .transition(.scale.combined(with: .opacity))
                            .id(Self.selectionActionsID)
                        } else if state.isOnChange {
                            changeGroup.id(Self.selectionActionsID)
                        } else if state.isOnLink {
                            linkGroup.id(Self.selectionActionsID)
                        } else if !state.selectedCommentIDs.isEmpty {
                            commentGroup.id(Self.selectionActionsID)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .animation(.snappy(duration: 0.2), value: state.selectedTableID)
                .animation(.snappy(duration: 0.2), value: state.isOnLink)
                .animation(.snappy(duration: 0.2), value: state.selectedCommentIDs)
                .animation(.snappy(duration: 0.2), value: state.isOnChange)
                .animation(.snappy(duration: 0.2), value: state.isOnImage)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .scrollBounceBehavior(.basedOnSize)
            // What can be done to a table just picked out sits at the far end
            // of the bar; bring it into view rather than leave it to be found.
            .onChange(of: state.selectedTableID) { _, selected in
                guard selected != nil else { return }
                withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(Self.selectionActionsID, anchor: .trailing) }
            }
            .onChange(of: state.isOnLink) { _, isOn in
                guard isOn else { return }
                withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(Self.selectionActionsID, anchor: .trailing) }
            }
        }
        .frame(height: 60)
    }

    private var styleMenu: some View {
        Menu {
            Picker("ActionBar.Style", selection: Binding(
                get: { format.styleChoice },
                set: { choice in if let choice { controller?.applyParagraphStyle(choice) } }
            )) {
                ForEach(ParagraphStyleChoice.allCases) { choice in
                    Text(choice.label).tag(Optional(choice))
                }
            }
        } label: {
            menuLabel("textformat")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityIdentifier("paragraphStyle")
        .accessibilityLabel("ActionBar.Style")
    }

    private var insertMenu: some View {
        Menu {
            Button("Insert.Table", systemImage: "tablecells") { state.presentedPanel = .insertTable }
            Button("Insert.Picture", systemImage: "photo") { state.isPickingPhoto = true }
            Menu("Insert.Shape", systemImage: "square.on.circle") {
                Button("Insert.TextBox", systemImage: "character.textbox") { controller?.insertShape("rect", isTextBox: true) }
                Divider()
                ForEach(Self.shapes, id: \.geometry) { shape in
                    Button(localizedKey("Shape.\(shape.geometry)"), systemImage: shape.symbol) {
                        controller?.insertShape(shape.geometry)
                    }
                }
            }
            Button("Insert.Link", systemImage: "link") { state.presentedPanel = .link }
            Button("Insert.Symbol", systemImage: "character") { state.presentedPanel = .symbols }
            Button("Insert.Equation", systemImage: "function") { state.presentedPanel = .equation }
            Button("Insert.Contents", systemImage: "list.bullet.rectangle") { controller?.insertTableOfContents() }
            Menu("Insert.Field", systemImage: "curlybraces") {
                Button("Field.Date") { controller?.insertField("DATE \\@ \"d MMMM yyyy\"") }
                Button("Field.Time") { controller?.insertField("TIME \\@ \"h:mm am/pm\"") }
                Button("Field.Page") { controller?.insertField("PAGE") }
                Button("Field.PageCount") { controller?.insertField("NUMPAGES") }
                Button("Field.Section") { controller?.insertField("SECTION") }
                Button("Field.WordCount") { controller?.insertField("NUMWORDS") }
                Button("Field.CharacterCount") { controller?.insertField("NUMCHARS") }
                Button("Field.FileName") { controller?.insertField("FILENAME") }
                Divider()
                Button("Field.CaptionFigure") { controller?.insertCaption(String(localized: "Caption.Figure")) }
                Button("Field.CaptionTable") { controller?.insertCaption(String(localized: "Caption.Table")) }
                Button("Field.CaptionEquation") { controller?.insertCaption(String(localized: "Caption.Equation")) }
                Divider()
                Button("Field.CrossReference") { state.presentedPanel = .crossReference }
            }
            Button("Insert.Bookmark", systemImage: "bookmark") {
                state.navigatorTab = .bookmarks
                state.presentedPanel = .navigator
            }
            Button("Insert.PageBreak", systemImage: "doc.on.doc") { controller?.insertPageBreak() }
            Menu("Insert.Breaks", systemImage: "rectangle.split.1x2") {
                Button("Insert.ColumnBreak") { controller?.insertColumnBreak() }
                Button("Insert.SectionNextPage") { controller?.insertSectionBreak(.nextPage) }
                Button("Insert.SectionContinuous") { controller?.insertSectionBreak(.continuous) }
                Button("Insert.SectionEvenPage") { controller?.insertSectionBreak(.evenPage) }
                Button("Insert.SectionOddPage") { controller?.insertSectionBreak(.oddPage) }
            }
            Button("Insert.HeaderFooter", systemImage: "menubar.rectangle") { state.presentedPanel = .headerFooter }
            Button("Insert.Comment", systemImage: "plus.bubble") { state.presentedPanel = .comments }
            Button("Insert.Footnote", systemImage: "text.append") { insertNote(.footnote) }
            Button("Insert.Endnote", systemImage: "text.badge.plus") { insertNote(.endnote) }
        } label: {
            menuLabel("plus")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityIdentifier("insert")
        .accessibilityLabel("ActionBar.Insert")
    }

    /// The shapes the Insert menu offers, with a symbol each.
    private static let shapes: [(geometry: String, symbol: String)] = [
        ("rect", "rectangle"), ("roundRect", "rectangle.roundedtop"), ("ellipse", "circle"), ("triangle", "triangle"),
        ("diamond", "diamond"), ("rightArrow", "arrow.right"), ("star5", "star"), ("line", "line.diagonal"),
    ]

    /// Inserts a note and opens the notes panel to write it.
    private func insertNote(_ kind: NoteKind) {
        state.focusedNoteKey = controller?.insertNote(kind)
        state.presentedPanel = .notes
    }

    /// What can be done to the table the selection is on.
    private var tableGroup: some View {
        group {
            panelAction("tablecells", label: "ActionBar.EditTable", panel: .table)
                .accessibilityIdentifier("editTable")
            action("trash", isOn: false, label: "ActionBar.DeleteTable") {
                controller?.deleteSelectedTable()
            }
        }
        .transition(.scale.combined(with: .opacity))
    }

    /// What can be done to the picture the selection is on.
    private var pictureGroup: some View {
        group {
            panelAction("photo", label: "ActionBar.EditPicture", panel: .picture)
                .accessibilityIdentifier("editPicture")
            action("trash", isOn: false, label: "Picture.Delete") { controller?.deleteSelectedImage() }
        }
        .transition(.scale.combined(with: .opacity))
    }

    /// Accepting or rejecting the tracked change the selection is on.
    private var changeGroup: some View {
        group {
            action("checkmark", isOn: false, label: "Review.Accept") { controller?.resolveChange(accept: true) }
                .accessibilityIdentifier("acceptChange")
            action("xmark", isOn: false, label: "Review.Reject") { controller?.resolveChange(accept: false) }
            panelAction("pencil.and.list.clipboard", label: "Toolbar.Review", panel: .review)
        }
        .transition(.scale.combined(with: .opacity))
    }

    /// The comments on the text at the selection.
    private var commentGroup: some View {
        group {
            action("text.bubble", isOn: state.presentedPanel == .comments, label: "ActionBar.ShowComments") {
                state.focusedCommentID = state.selectedCommentIDs.first
                state.presentedPanel = .comments
            }
            .matchedTransitionSource(id: EditorPanel.comments, in: namespace)
            .accessibilityIdentifier("showComments")
        }
        .transition(.scale.combined(with: .opacity))
    }

    /// What can be done to the link the selection is in.
    private var linkGroup: some View {
        group {
            if let link = controller?.selectedLink?.link, link.url == nil, let anchor = link.anchor {
                action("bookmark", isOn: false, label: "Link.Open") { controller?.followBookmark(anchor) }
            }
            panelAction("link", label: "ActionBar.EditLink", panel: .link)
                .accessibilityIdentifier("editLink")
            action("link.badge.minus", isOn: false, label: "Link.Remove") { controller?.removeLink() }
        }
        .transition(.scale.combined(with: .opacity))
    }

    private func menuLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17))
            .frame(width: 44, height: 44)
            .foregroundStyle(Color.primary)
            .contentShape(.circle)
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
        }
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func action(
        _ symbol: String, isOn: Bool, label: LocalizedStringKey, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .frame(width: 44, height: 44)
                .foregroundStyle(isOn ? Color.accentColor : .primary)
                // A round highlight, so an active control reads as a lit key.
                .background(isOn ? Color.accentColor.opacity(0.2) : .clear, in: .circle)
                // The whole key, not just the glyph's ink, takes the tap.
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("action.\(symbol)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// A button that opens a panel and acts as that panel's zoom source.
    private func panelAction(_ symbol: String, label: LocalizedStringKey, panel: EditorPanel) -> some View {
        action(symbol, isOn: state.presentedPanel == panel, label: label) {
            state.presentedPanel = panel
        }
        .matchedTransitionSource(id: panel, in: namespace)
    }
}
