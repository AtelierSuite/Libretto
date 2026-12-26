import LibrettoEngine
import SwiftUI

/// Edits the headers and footers: their text, the page number and count in
/// them, how they are aligned, and whether the first page and even pages
/// have their own.
struct HeaderFooterPanel: View {
    @Binding var document: WordDocument
    @Bindable var state: EditorState
    @State private var kind: HeaderFooterKind = .default

    /// The section the selection is in, whose headers and footers these are.
    private var section: PageSetup { state.controller?.currentSection.setup ?? document.pageSetup }
    private var references: HeaderFooterReferences { section.headerFooters }

    private var kinds: [HeaderFooterKind] {
        [.default] + (references.titlePage ? [.first] : []) + (document.evenAndOddHeaders ? [.even] : [])
    }

    var body: some View {
        Form {
            Section {
                Toggle("HeaderFooter.DifferentFirstPage", isOn: Binding(
                    get: { references.titlePage },
                    set: { isOn in changeSection { $0.headerFooters.titlePage = isOn } }
                ))
                .accessibilityIdentifier("headerFooter.firstPage")
                Toggle("HeaderFooter.DifferentOddEven", isOn: Binding(
                    get: { document.evenAndOddHeaders },
                    set: { isOn in change { $0.evenAndOddHeaders = isOn } }
                ))
                if kinds.count > 1 {
                    Picker("HeaderFooter.Pages", selection: $kind) {
                        ForEach(kinds, id: \.self) { kind in Text(label(kind)).tag(kind) }
                    }
                    .pickerStyle(.segmented)
                }
            }
            editor(isFooter: false)
            editor(isFooter: true)
        }
        .formStyle(.grouped)
        .onChange(of: kinds) { _, kinds in if !kinds.contains(kind) { kind = .default } }
    }

    private func label(_ kind: HeaderFooterKind) -> String {
        switch kind {
        case .default:
            return String(localized: document.evenAndOddHeaders ? "HeaderFooter.OddPages" : "HeaderFooter.AllPages")
        case .first: return String(localized: "HeaderFooter.FirstPage")
        case .even: return String(localized: "HeaderFooter.EvenPages")
        }
    }

    private func current(isFooter: Bool) -> HeaderFooterText? {
        document.headerFooter(kind, isFooter: isFooter, in: section)
    }

    private func editor(isFooter: Bool) -> some View {
        let text = current(isFooter: isFooter)
        return Section {
            if let text, text.hasRichContent, !text.isEdited {
                let fields = document.marginFields.filter { field in
                    let id = field.id.split(separator: "/", maxSplits: 2).last.map(String.init) ?? ""
                    return document.headerFooters[id]?.partPath == text.partPath
                }
                ForEach(fields) { field in
                    TextField(field.title, text: Binding(
                        get: { field.value },
                        set: { value in change { _ = $0.editInspectorField(field.id, value: value) } }
                    ))
                    .disabled(field.locked)
                    .accessibilityIdentifier(field.id)
                }
                Text("HeaderFooter.RichContent").font(.footnote).foregroundStyle(.secondary)
            } else {
                TextField(
                    isFooter ? "HeaderFooter.Footer.Placeholder" : "HeaderFooter.Header.Placeholder",
                    text: Binding(get: { text?.text ?? "" }, set: { value in edit(isFooter: isFooter) { $0.text = value } }),
                    axis: .vertical
                )
                .lineLimit(1...4)
                .accessibilityIdentifier(isFooter ? "footer.text" : "header.text")
            }
            Picker("Paragraph.Alignment", selection: Binding(
                get: { text?.alignment ?? .leading },
                set: { value in
                    if let id = richPart(isFooter: isFooter) {
                        change { $0.alignMargin(id, to: value) }
                    } else {
                        edit(isFooter: isFooter) { $0.alignment = value }
                    }
                }
            )) {
                ForEach([ParagraphAlignment.leading, .center, .trailing], id: \.self) { alignment in
                    Image(systemName: alignment.symbolName).accessibilityLabel(alignment.label).tag(alignment)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack {
                Button("HeaderFooter.PageNumber", systemImage: "number") {
                    appendNumber(isFooter: isFooter, total: false)
                }
                Spacer()
                Button("HeaderFooter.PageCount", systemImage: "doc.on.doc") {
                    appendNumber(isFooter: isFooter, total: true)
                }
            }
            .buttonStyle(.borderless)
        } header: {
            Text(isFooter ? "HeaderFooter.Footer" : "HeaderFooter.Header")
        } footer: {
            if !isFooter && (text?.hasRichContent != true || text?.isEdited == true) { Text("HeaderFooter.Fields") }
        }
    }

    private func richPart(isFooter: Bool) -> String? {
        guard let text = current(isFooter: isFooter), text.hasRichContent, !text.isEdited else { return nil }
        return (isFooter ? references.footers : references.headers)[kind]
    }

    private func appendNumber(isFooter: Bool, total: Bool) {
        if let id = richPart(isFooter: isFooter) {
            change { $0.appendMarginNumber(id, total: total) }
        } else {
            edit(isFooter: isFooter) { $0.text += total ? HeaderFooterText.pageCountPlaceholder : HeaderFooterText.pageNumberPlaceholder }
        }
    }

    /// Changes the header or footer this kind of page shows, giving it a part of its own if it has none.
    private func edit(isFooter: Bool, _ change: (inout HeaderFooterText) -> Void) {
        let kind = kind
        let section = section
        let references = isFooter ? section.headerFooters.footers : section.headerFooters.headers
        if let id = references[kind], var text = document.headerFooters[id] {
            change(&text)
            text.isEdited = true
            self.change { $0.headerFooters[id] = text }
            return
        }
        // A new part looks like the default one, if there is one.
        var text = document.headerFooter(.default, isFooter: isFooter, in: section)
            .map { HeaderFooterText(text: "", alignment: $0.alignment, isFooter: isFooter,
                                    paragraphPropertiesXML: $0.paragraphPropertiesXML,
                                    runPropertiesXML: $0.runPropertiesXML) }
            ?? HeaderFooterText(text: "", isFooter: isFooter)
        change(&text)
        text.isEdited = true
        let id = document.unusedHeaderFooterID(isFooter: isFooter)
        changeSection(adding: [id: text]) { setup in
            if isFooter {
                setup.headerFooters.footers[kind] = id
            } else {
                setup.headerFooters.headers[kind] = id
            }
        }
    }

    /// Changes the setup of the section the selection is in.
    private func changeSection(
        adding parts: [String: HeaderFooterText] = [:], _ edit: (inout PageSetup) -> Void
    ) {
        state.pendingScope = .headerFooter
        if let controller = state.controller {
            controller.updateSection(adding: parts, edit)
        } else {
            document.headerFooters.merge(parts) { _, new in new }
            edit(&document.pageSetup)
        }
    }

    private func change(_ edit: (inout WordDocument) -> Void) {
        state.controller?.flush()
        state.pendingScope = .headerFooter
        edit(&document)
    }
}
