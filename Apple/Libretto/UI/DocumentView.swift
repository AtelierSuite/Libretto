import LibrettoEngine
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The document's root view: the pages or the reader, the floating action
/// bar, and the navigation bar's controls.
struct DocumentView: View {
    @Binding var document: LibrettoDocument
    var fileName: String?
    /// Whether the file can be saved where it is: not, say, one in a
    /// read-only folder, or one Libretto cannot write back.
    var isEditable = true
    @State private var state = EditorState()
    @State private var history = DocumentHistory()
    @State private var bottomToolbarInset: CGFloat = 0
    @State private var photo: PhotosPickerItem?
    /// Whether the document is being saved as a copy somewhere the user picks.
    @State private var isSavingCopy = false
    /// The line number typed into the Go to Line prompt.
    @State private var lineNumber = ""
    /// The document as it was opened or last saved as a copy, for a document
    /// that cannot be saved where it is. `nil` for one that saves itself.
    @State private var keptDocument: WordDocument?
    /// Whether there are changes that only a copy would keep.
    @State private var hasUnsavedChanges = false
    /// Whether a Pages document has changes saving it as one would not keep.
    @State private var hasUnsavablePagesChanges = false
    /// Whether a Markdown file's source is shown as it reads.
    @State private var isPreviewingMarkdown = false
    /// The mode this window was last in, so it comes back the same way.
    @SceneStorage("viewMode") private var storedMode: String?
    @Environment(\.undoManager) private var undoManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Namespace private var panelTransition

    private var wordDocument: Binding<WordDocument> {
        Binding(get: { document.document }, set: { next in
            guard document.document.permits(next, edit: state.pendingScope.protectedEdit) else {
                state.pendingScope = .other
                if let controller = state.controller {
                    controller.document = document.document
                    controller.render()
                }
                return
            }
            document.document = next
        })
    }

    var body: some View {
        content
        .safeAreaInset(edge: .top, spacing: 0) {
            if !savesInPlace {
                readOnlyNotice
            } else if hasUnsavablePagesChanges {
                pagesNotice
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Code is edited as text: there is nothing to format.
            if isPreviewingMarkdown, isCode {
                EmptyView()
            } else if !isCode {
                if state.viewMode == .page {
                    if !state.isFinding {
                        FloatingActionBar(state: state, namespace: panelTransition)
                            .padding(.bottom, 8 + bottomToolbarInset)
                            .transition(.opacity)
                    }
                } else {
                    editButton
                        .padding(.bottom, bottomToolbarInset)
                }
            } else {
                textFileMenu
                    .padding(.bottom, 8 + bottomToolbarInset)
            }
        }
            .background {
                ToolbarBottomSafeAreaReader { bottomToolbarInset = $0 }
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .onAppear {
                state.fileName = fileName
                if let storedMode, let mode = ViewMode(rawValue: storedMode) {
                    state.viewMode = mode
                } else {
                    // A phone opens documents to read; anything wider, to work on. One laid out on its
                    // pages, such as a poster, has no text to reflow, so it is shown as its pages.
                    state.viewMode = horizontalSizeClass == .compact && !document.document.isLaidOutOnPages ? .mobile : .page
                }
                attachHistory()
                if keptDocument == nil, !savesInPlace { keptDocument = document.document }
            }
            .onChange(of: undoManager) { _, _ in attachHistory() }
            .onChange(of: document.document) { old, new in
                history.record(from: old, to: new, scope: state.pendingScope)
                state.pendingScope = .other
                if let keptDocument { hasUnsavedChanges = new != keptDocument }
                if savesPages { hasUnsavablePagesChanges = PagesWriter.hasUnsavableChanges(new) }
            }
            .toolbar { navigationToolbar }
            .sheet(item: $state.presentedPanel) { panel in
                NavigationStack {
                    panelContent(panel)
                        .navigationTitle(panel.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationBarBackButtonHidden()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                // `.confirm` is the SDK's label-less Done button.
                                Button(role: .confirm) { state.presentedPanel = nil }
                            }
                        }
                }
                .navigationTransition(.zoom(sourceID: panel, in: panelTransition))
                // Half height only: the document stays in view beside the
                // panel, so a change can be seen as it is made. Longer panels
                // scroll within the sheet rather than growing it.
                .presentationDetents([.medium])
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.hidden)
                .presentationBackground(.regularMaterial)
            }
            .sheet(isPresented: $state.isShowingUnsupportedFeatureNotice) {
                NavigationStack {
                    UnsupportedFeatureNotice(
                        report: document.unsupportedFeatures, fontSubstitutions: document.fontSubstitutions,
                        isImported: document.document.importedFormat != nil, keepsWhatIsLeftOut: savesPages
                    )
                        .navigationBarBackButtonHidden()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(role: .confirm) { state.isShowingUnsupportedFeatureNotice = false }
                            }
                        }
                }
                .presentationDetents([.medium])
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.hidden)
            }
            .fileExporter(
                isPresented: $isSavingCopy, document: document, contentType: copyType,
                defaultFilename: export.name
            ) { result in
                switch result {
                case .success:
                    if keptDocument != nil {
                        keptDocument = document.document
                        hasUnsavedChanges = false
                    }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { state.errorMessage = error.localizedDescription }
                }
            }
            .photosPicker(isPresented: $state.isPickingPhoto, selection: $photo, matching: .images)
            .onChange(of: photo) { _, item in
                guard let item else { return }
                photo = nil
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        state.errorMessage = String(localized: "Alert.Picture.Failed")
                        return
                    }
                    state.controller?.insertImage(data)
                }
            }
            .alert(
                "Alert.Error.Title",
                isPresented: Binding(
                    get: { state.errorMessage != nil },
                    set: { if !$0 { state.errorMessage = nil } }
                )
            ) {
                Button("Common.OK", role: .cancel) { state.errorMessage = nil }
            } message: {
                Text(state.errorMessage ?? "")
            }
            .alert("CodeEditor.GoToLine.Title", isPresented: $state.isGoingToLine) {
                TextField("CodeEditor.GoToLine.Placeholder", text: $lineNumber)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("lineNumber")
                Button("CodeEditor.GoToLine.Go", action: goToLine)
                    .keyboardShortcut(.defaultAction)
                Button("Common.Cancel", role: .cancel) { lineNumber = "" }
            } message: {
                Text(String(format: String(localized: "CodeEditor.GoToLine.Message"), state.codeEditor?.lineCount ?? 1))
            }
    }

    /// Whether the document is source code, which opens in the code editor.
    private var isCode: Bool { document.document.sourceLanguage != nil }

    @ViewBuilder
    private var content: some View {
        if isPreviewingMarkdown, document.isMarkdown, isCode {
            MarkdownPreviewView(text: PlainText.text(of: document.document))
                .ignoresSafeArea(edges: .bottom)
        } else if let language = document.document.sourceLanguage {
            CodeEditorView(document: wordDocument, language: language, state: state)
                .ignoresSafeArea(edges: .bottom)
        } else {
            pagesOrReader
        }
    }

    @ViewBuilder
    private var pagesOrReader: some View {
        switch state.viewMode {
        case .page:
            PageView(document: wordDocument, state: state)
                .ignoresSafeArea(edges: .bottom)
        case .mobile:
            MobileReaderView(document: document.document)
        }
    }

    /// The reader is for reading; this is the way back to editing.
    private var editButton: some View {
        HStack {
            Spacer()
            Button {
                setMode(.page)
            } label: {
                Label("Mobile.Edit", systemImage: "pencil")
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityIdentifier("editInPageView")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    /// The file's line ending and encoding, under the code, and the way to
    /// change what it is saved with.
    private var textFileMenu: some View {
        let file = document.document
        return HStack {
            Spacer()
            Menu {
                Picker(selection: Binding(get: { file.lineEnding }, set: { ending in
                    changeTextFile { $0.lineEnding = ending }
                })) {
                    ForEach(LineEnding.allCases, id: \.self) { Text($0.displayName).tag($0) }
                } label: {
                    Label("CodeEditor.LineEndings", systemImage: "return")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("lineEnding")
                Picker(selection: Binding(get: { file.textEncoding }, set: { encoding in
                    changeTextFile { $0.textEncoding = encoding }
                })) {
                    ForEach(TextEncoding.allCases, id: \.self) { Text($0.displayName).tag($0) }
                } label: {
                    Label("CodeEditor.Encoding", systemImage: "character.textbox")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("textEncoding")
            } label: {
                Text(verbatim: "\(file.lineEnding.name)  \(file.textEncoding.name)")
                    .font(.footnote.monospaced().weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel(Text("CodeEditor.TextFile"))
            .accessibilityValue(Text(verbatim: "\(file.lineEnding.displayName), \(file.textEncoding.displayName)"))
            .accessibilityIdentifier("textFile")
        }
        .padding(.horizontal, 20)
    }

    /// Changes how the file is saved, once typing on its way to the document has reached it.
    /// An encoding that cannot write all of the text is turned down, the text left as it is.
    private func changeTextFile(_ change: (inout WordDocument) -> Void) {
        state.codeEditor?.flush()
        var changed = document.document
        change(&changed)
        guard changed.textEncoding.canEncode(PlainText.text(of: changed)) else {
            state.errorMessage = String(
                format: String(localized: "CodeEditor.Encoding.Unwritable"), changed.textEncoding.displayName
            )
            return
        }
        state.pendingScope = .other
        document.document = changed
    }

    private var markdownMode: MarkdownMode {
        if !isCode { return .richText }
        return isPreviewingMarkdown ? .preview : .source
    }

    /// Shows a Markdown file as its source, as it reads, or as rich text to
    /// edit, turning the document from source into rich text and back as it goes.
    private func setMarkdownMode(_ mode: MarkdownMode) {
        guard mode != markdownMode else { return }
        state.codeEditor?.flush()
        state.controller?.flush()
        state.presentedPanel = nil
        state.pendingScope = .other
        if mode == .richText {
            let (rich, kept) = MarkdownEditing.richText(from: document.document)
            document.markdownKept = kept
            history.convert(to: rich)
            isPreviewingMarkdown = false
            setMode(.page)
        } else {
            if !isCode {
                history.convert(to: MarkdownEditing.source(from: document.document, kept: document.markdownKept))
            }
            isPreviewingMarkdown = mode == .preview
        }
    }

    /// Switches a Markdown file between its source, its preview and rich text.
    @ViewBuilder
    private var markdownModePicker: some View {
        if document.isMarkdown {
            Menu {
                markdownModeChoices
            } label: {
                Label("Markdown.Mode", systemImage: markdownMode.symbolName)
            }
            .accessibilityIdentifier("markdownMode")
        }
    }

    private var markdownModeChoices: some View {
        Picker(selection: Binding(get: { markdownMode }, set: { setMarkdownMode($0) })) {
            ForEach(MarkdownMode.allCases) { mode in
                Label(mode.label, systemImage: mode.symbolName).tag(mode)
            }
        } label: {
            Text("Markdown.Mode")
        }
        .pickerStyle(.inline)
    }

    /// Opens a panel, on the pages, where panels act on the selection.
    private func openPanel(_ panel: EditorPanel) {
        setMode(.page)
        state.presentedPanel = panel
    }

    /// Opens the find bar. The reader has none, so find goes to the pages.
    private func find() {
        if isPreviewingMarkdown {
            setMarkdownMode(.source)
            DispatchQueue.main.async { state.codeEditor?.showFind() }
        } else if isCode {
            state.codeEditor?.showFind()
        } else if state.viewMode == .page, let controller = state.controller {
            controller.showFind()
        } else {
            state.wantsFind = true
            setMode(.page)
        }
    }

    /// Goes to the line typed into the prompt; anything but a number goes nowhere.
    private func goToLine() {
        defer { lineNumber = "" }
        guard let number = Int(lineNumber.trimmingCharacters(in: .whitespaces)) else { return }
        // Once the prompt is gone, so the text can take the keyboard back from it.
        DispatchQueue.main.async { state.codeEditor?.goToLine(number) }
    }

    private func setMode(_ mode: ViewMode) {
        guard mode != state.viewMode else { return }
        // Typing still on its way to the document goes with it.
        state.controller?.flush()
        state.presentedPanel = nil
        withAnimation(.snappy(duration: 0.25)) { state.viewMode = mode }
        storedMode = mode.rawValue
    }

    // MARK: - Panels

    @ViewBuilder
    private func panelContent(_ panel: EditorPanel) -> some View {
        switch panel {
        case .format: FormatPanel(state: state)
        case .paragraph: ParagraphPanel(document: wordDocument, state: state)
        case .pageSetup: PageSetupPanel(document: wordDocument, state: state)
        case .table: TablePanel(document: wordDocument, state: state)
        case .insertTable: InsertTablePanel(state: state)
        case .link: LinkPanel(state: state)
        case .headerFooter: HeaderFooterPanel(document: wordDocument, state: state)
        case .comments: CommentsPanel(document: wordDocument, state: state)
        case .review: ReviewPanel(document: wordDocument, state: state)
        case .notes: NotesPanel(document: wordDocument, state: state)
        case .navigator: NavigatorPanel(document: wordDocument, state: state)
        case .crossReference: CrossReferencePanel(document: wordDocument, state: state)
        case .symbols: SymbolPanel(state: state)
        case .picture: PicturePanel(document: wordDocument, state: state)
        case .equation: EquationPanel(state: state)
        }
    }

    // MARK: - Toolbars

    private func attachHistory() {
        let document = $document
        history.attach(
            to: undoManager,
            read: { document.wrappedValue.document },
            write: { document.wrappedValue.document = $0 },
            restored: { _, _ in /* The page view renders whatever the document now is. */ }
        )
    }

    /// On iPad the everyday actions sit in the bar and the rest in the "…"
    /// menu. A phone has room only for undo and redo, so everything else is
    /// gathered into the menu. A menu of its own rather than secondary
    /// actions, which iPad would spread across the bar. Pinned trailing so
    /// the bar never folds Redo into an overflow menu.
    @ToolbarContentBuilder
    private var navigationToolbar: some ToolbarContent {
        if horizontalSizeClass == .regular {
            if document.isMarkdown {
                ToolbarItem(placement: .topBarTrailing) { markdownModePicker }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItemGroup(placement: .topBarTrailing) { editButtons }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItemGroup(placement: .topBarTrailing) { undoButtons }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) { findButton }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItemGroup(placement: .topBarTrailing) {
                shareButton
                moreMenu {
                    panelButtons
                    viewModePicker
                    indentPicker
                    Section { sourceCodeLink }
                }
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) { undoButtons }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu {
                    if document.isMarkdown {
                        markdownModeChoices
                    }
                    Section { editButtons }
                    Section { findButton }
                    Section {
                        shareButton
                        sourceCodeLink
                    }
                    panelButtons
                    viewModePicker
                    indentPicker
                }
            }
        }
    }

    private func moreMenu(@ViewBuilder content: () -> some View) -> some View {
        Menu(content: content) {
            Label("Toolbar.More", systemImage: "ellipsis")
        }
    }

    @ViewBuilder
    private var editButtons: some View {
        Button("Toolbar.Cut", systemImage: "scissors") { sendEditAction(#selector(UIResponderStandardEditActions.cut(_:))) }
        Button("Toolbar.Copy", systemImage: "document.on.document") { sendEditAction(#selector(UIResponderStandardEditActions.copy(_:))) }
        Button("Toolbar.Paste", systemImage: "document.on.clipboard") { sendEditAction(#selector(UIResponderStandardEditActions.paste(_:))) }
    }

    @ViewBuilder
    private var undoButtons: some View {
        Button("Toolbar.Undo", systemImage: "arrow.uturn.backward", action: undo)
            .disabled(!history.canUndo)
            .keyboardShortcut("z", modifiers: .command)
            .accessibilityIdentifier("undo")
        Button("Toolbar.Redo", systemImage: "arrow.uturn.forward", action: redo)
            .disabled(!history.canRedo)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .accessibilityIdentifier("redo")
    }

    private var shareButton: some View {
        ShareLink(item: export, preview: SharePreview(export.name, image: Image(systemName: "doc.text"))) {
            Label("Toolbar.Share.Label", systemImage: "square.and.arrow.up")
        }
    }

    /// Whether changes are saved to the file they were made in: a Pages
    /// document's too, unless Libretto cannot write it back.
    private var savesInPlace: Bool { isEditable && (document.document.importedFormat == nil || savesPages) }

    private var isImported: Bool { document.document.importedFormat != nil }

    /// Whether the document is a Pages document its edits are saved back into.
    private var savesPages: Bool { document.document.pagesSource?.body != nil }

    /// The type a copy is saved as: a Word document for one converted from
    /// another format that cannot keep the changes, and otherwise the type
    /// the file already is.
    private var copyType: UTType {
        if isImported, !savesPages || hasUnsavablePagesChanges { return .openXMLDocument }
        let pathExtension = (fileName as NSString?)?.pathExtension ?? ""
        return UTType(filenameExtension: pathExtension).flatMap { type in
            LibrettoDocument.writableContentTypes.contains { type.conforms(to: $0) } ? type : nil
        } ?? .openXMLDocument
    }

    /// Says a document cannot be saved where it is, and offers the way to
    /// keep what is done to it. Once it has been changed, says those changes
    /// are not saved, as nothing else will.
    private var readOnlyNotice: some View {
        HStack(spacing: 12) {
            Group {
                if hasUnsavedChanges {
                    Label {
                        Text(isImported ? "Notice.Imported.Unsaved" : "Notice.ReadOnly.Unsaved").foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } else {
                    Label(isImported ? "Notice.Imported.Message" : "Notice.ReadOnly.Message", systemImage: "lock.doc")
                        .foregroundStyle(.secondary)
                }
            }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(isImported ? "Notice.Imported.Save" : "Notice.ReadOnly.Save") { isSavingCopy = true }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("saveCopy")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readOnlyNotice")
    }

    /// Says some changes to a Pages document will not be saved in it, and
    /// offers to keep them in a Word document.
    private var pagesNotice: some View {
        HStack(spacing: 12) {
            Label {
                Text("Notice.Pages.Unsaved").foregroundStyle(.primary)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Notice.Imported.Save") { isSavingCopy = true }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("saveCopy")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pagesNotice")
    }

    private var findButton: some View {
        Button("Toolbar.Find", systemImage: "magnifyingglass", action: find)
            .accessibilityIdentifier("find")
    }

    private var sourceCodeLink: some View {
        Link(destination: URL(string: "https://github.com/AtelierSuite/Libretto")!) {
            Label("Toolbar.SourceCode", systemImage: "chevron.left.forwardslash.chevron.right")
        }
    }

    @ViewBuilder
    private var panelButtons: some View {
        Section {
            if isCode {
                Button("CodeEditor.GoToLine", systemImage: "arrow.forward.to.line") { state.isGoingToLine = true }
                    .accessibilityIdentifier("goToLine")
            }
            if !isCode {
                Button("Toolbar.Comments", systemImage: "text.bubble") { openPanel(.comments) }
                    .accessibilityIdentifier("comments")
                Button("Toolbar.Review", systemImage: "pencil.and.list.clipboard") { openPanel(.review) }
                    .accessibilityIdentifier("review")
                Button("Toolbar.Notes", systemImage: "text.append") { openPanel(.notes) }
                    .accessibilityIdentifier("notes")
                Button("Toolbar.Navigator", systemImage: "list.bullet.indent") {
                    state.navigatorTab = .headings
                    openPanel(.navigator)
                }
                .accessibilityIdentifier("navigator")
                Toggle("Toolbar.ShowHiddenText", systemImage: "eye.slash", isOn: Binding(
                    get: { state.showsHiddenText },
                    set: { shows in
                        state.showsHiddenText = shows
                        state.controller?.showsHiddenText = shows
                    }
                ))
                Button("Toolbar.UpdateFields", systemImage: "arrow.clockwise") {
                    setMode(.page)
                    state.controller?.updateTableOfContents()
                }
            }
            if !document.unsupportedFeatures.isEmpty || !document.fontSubstitutions.isEmpty {
                Button("Toolbar.UnsupportedFeatures.Label", systemImage: "exclamationmark.triangle") {
                    state.isShowingUnsupportedFeatureNotice = true
                }
                .accessibilityIdentifier("unsupportedFeatures")
            }
        }
    }

    @ViewBuilder
    private var viewModePicker: some View {
        if !isCode {
            Section {
                Picker(selection: Binding(get: { state.viewMode }, set: { setMode($0) })) {
                    ForEach(ViewMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.symbolName).tag(mode)
                    }
                } label: {
                    Label("Toolbar.ViewMode", systemImage: state.viewMode.symbolName)
                }
                .accessibilityIdentifier("viewMode")
            }
        }
    }

    /// What the code editor indents with, for when the file's own lines do not say, or say otherwise.
    @ViewBuilder
    private var indentPicker: some View {
        if isCode, let unit = state.codeIndentUnit {
            Section {
                Picker(selection: Binding(get: { unit }, set: { state.codeIndentUnit = $0 })) {
                    ForEach(unit.choices) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                } label: {
                    Label("Toolbar.Indentation", systemImage: "increase.indent")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("indentation")
            }
        }
    }

    private func undo() {
        state.controller?.flush()
        state.codeEditor?.flush()
        history.undo()
    }

    private func redo() {
        state.controller?.flush()
        state.codeEditor?.flush()
        history.redo()
    }

    /// Sends cut, copy or paste to whichever text view is being edited.
    private func sendEditAction(_ action: Selector) {
        UIApplication.shared.sendAction(action, to: nil, from: nil, for: nil)
    }

    private var export: DocumentExport {
        DocumentExport(
            // Markdown being edited as rich text is still a Markdown file.
            document: document.isMarkdown && !isCode
                ? MarkdownEditing.source(from: document.document, kept: document.markdownKept) : document.document,
            name: fileName.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Document.DefaultName")
        )
    }
}

/// What the More menu's warning says: which parts of the file Libretto can
/// only show and keep, that macros never run, what it draws differently
/// from Word or Pages, and the fonts it draws in place of ones not installed.
///
/// A sheet rather than an alert: nothing here needs deciding, so it has no
/// business stopping the user before they have seen their document.
private struct UnsupportedFeatureNotice: View {
    var report: UnsupportedFeatureReport
    var fontSubstitutions: [FontSubstitution] = []
    /// Converted from another format, which leaves out what it cannot bring across.
    var isImported = false
    /// Saved back into the file it came from, which keeps what was left out.
    var keepsWhatIsLeftOut = false

    var body: some View {
        let readOnly = report.readOnlyFeatures
        let drawnDifferently = report.drawnDifferentlyFeatures
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !readOnly.isEmpty {
                    section(
                        keepsWhatIsLeftOut ? "Notice.UnsupportedFeatures.PagesMessage"
                            : isImported ? "Notice.UnsupportedFeatures.ImportedMessage" : "Notice.UnsupportedFeatures.Message",
                        features: readOnly
                    )
                }
                if !drawnDifferently.isEmpty {
                    section("Notice.DrawnDifferently.Message", features: drawnDifferently)
                        .padding(.top, readOnly.isEmpty ? 0 : 8)
                        .accessibilityIdentifier("drawnDifferently")
                }
                if !fontSubstitutions.isEmpty {
                    section("Notice.MissingFonts.Message", items: fontSubstitutions.map(\.label))
                        .padding(.top, readOnly.isEmpty && drawnDifferently.isEmpty ? 0 : 8)
                        .accessibilityIdentifier("missingFonts")
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .navigationTitle(readOnly.isEmpty ? "Notice.DrawnDifferently.Title" : "Notice.UnsupportedFeatures.Title")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(_ message: LocalizedStringKey, features: [UnsupportedFeatureReport.Feature]) -> some View {
        section(message, items: features.map { ($0.label, $0 == .macros) })
    }

    private func section(_ message: LocalizedStringKey, items: [String]) -> some View {
        section(message, items: items.map { ($0, false) })
    }

    private func section(_ message: LocalizedStringKey, items: [(label: String, isMacro: Bool)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.label) { item in
                    Label(item.label, systemImage: item.isMacro ? "curlybraces" : "circle.fill")
                        .font(.callout)
                        .labelStyle(BulletLabelStyle(isMacro: item.isMacro))
                }
            }
        }
    }

    private struct BulletLabelStyle: LabelStyle {
        var isMacro: Bool

        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                configuration.icon
                    .font(isMacro ? .caption : .system(size: 5))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                configuration.title
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ToolbarBottomSafeAreaReader: UIViewRepresentable {
    let insetChanged: (CGFloat) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.insetChanged = insetChanged
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.insetChanged = insetChanged
        view.setNeedsLayout()
    }

    final class ObserverView: UIView {
        var insetChanged: ((CGFloat) -> Void)?
        private var lastInset: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let window else { return }
            let frameInWindow = convert(bounds, to: window)
            let safeBottom = window.bounds.maxY - window.safeAreaInsets.bottom
            let inset = max(0, frameInWindow.maxY - safeBottom)
            guard lastInset != inset else { return }
            lastInset = inset
            let insetChanged = insetChanged
            DispatchQueue.main.async { insetChanged?(inset) }
        }
    }
}
