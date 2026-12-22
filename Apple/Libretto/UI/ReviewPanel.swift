import LibrettoEngine
import SwiftUI
import PhotosUI

/// Tracked changes: recording them, stepping through them, and accepting or
/// rejecting them one at a time or all at once.
struct ReviewPanel: View {
    @Binding var document: WordDocument
    @Bindable var state: EditorState
    @AppStorage(Reviewer.nameKey) private var authorName = ""

    private var controller: DocumentTextController? { state.controller }
    private var hasChanges: Bool { document.hasRevisions }

    private func resolve(_ change: StructuralChange, accept: Bool) {
        guard let controller else { return }
        controller.flush()
        guard controller.document.resolveStructure(change.id, accept: accept) else { return }
        state.pendingScope = .review
        controller.render()
        controller.onChange?(controller.document)
    }

    private func answer(_ field: WordFormField) -> some View {
        FormAnswer(field: field) { value in
            guard let controller else { return false }
            controller.flush()
            guard controller.document.editInspectorField(field.id, value: value) else { return false }
            state.pendingScope = field.id.hasPrefix("property/") ? .review : .form(field.id, value)
            controller.render()
            controller.onChange?(controller.document)
            return true
        }
    }

    var body: some View {
        Form {
            if let protection = document.protection {
                Section {
                    Label(protection.label, systemImage: "lock")
                    if !protection.requiresPassword {
                        Button(protection.action) {
                            guard let controller else { return }
                            controller.flush()
                            guard controller.document.stopProtection() else { return }
                            state.pendingScope = .stopProtection
                            controller.render()
                            controller.onChange?(controller.document)
                        }
                    }
                }
            }
            let fields = document.formFields
            if !fields.isEmpty {
                Section(WordFormField.heading) {
                    ForEach(fields) { field in
                        answer(field).disabled(field.locked || !document.allowsForms)
                    }
                }
            }
            let boxes = document.textBoxFields
            if !boxes.isEmpty {
                Section {
                    DisclosureGroup(WordDocument.textBoxesHeading) {
                        ForEach(boxes) { field in answer(field).disabled(field.locked) }
                    }
                }
            }
            let embedded = document.embeddedFields
            if !embedded.isEmpty {
                Section {
                    DisclosureGroup(WordDocument.embeddedHeading) {
                        ForEach(embedded) { field in answer(field).disabled(field.locked) }
                    }
                }
            }
            let pictures = document.pictureFields
            if !pictures.isEmpty {
                Section {
                    DisclosureGroup(WordDocument.picturesHeading) {
                        ForEach(pictures) { field in answer(field).disabled(field.locked) }
                    }
                }
            }
            Section {
                DisclosureGroup(WordDocument.propertiesHeading) {
                    ForEach(document.propertyFields) { field in
                        answer(field).disabled(field.locked)
                    }
                }
            }
            Section {
                Toggle("Review.TrackChanges", isOn: Binding(
                    get: { document.trackRevisions },
                    set: { controller?.setTracking($0) }
                ))
                .disabled(document.protection != nil)
                .accessibilityIdentifier("review.track")
            } footer: {
                Text("Review.TrackChanges.Footer")
            }

            Section {
                HStack {
                    Button("Review.Previous", systemImage: "chevron.up") { controller?.selectChange(forward: false) }
                    Spacer()
                    Text(String(format: String(localized: "Review.Count"), (controller?.changeCount ?? 0) + document.structuralChanges.count))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                    Button("Review.Next", systemImage: "chevron.down") { controller?.selectChange(forward: true) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                HStack {
                    Button("Review.Accept", systemImage: "checkmark") { controller?.resolveChange(accept: true) }
                        .disabled(!state.isOnChange)
                    Spacer()
                    Button("Review.Reject", systemImage: "xmark") { controller?.resolveChange(accept: false) }
                        .disabled(!state.isOnChange)
                }
                .buttonStyle(.borderless)
                ForEach(document.structuralChanges) { change in
                    VStack(alignment: .leading) {
                        Text(change.label)
                        HStack {
                            Button("Review.Accept") { resolve(change, accept: true) }
                            Spacer()
                            Button("Review.Reject") { resolve(change, accept: false) }
                        }
                        .buttonStyle(.borderless)
                        .disabled(document.protection != nil)
                    }
                }
            } header: {
                Text("Review.Section.Changes")
            }

            Section {
                Button("Review.AcceptAll", systemImage: "checkmark.circle") { controller?.resolveAllChanges(accept: true) }
                    .accessibilityIdentifier("review.acceptAll")
                Button("Review.RejectAll", systemImage: "xmark.circle", role: .destructive) {
                    controller?.resolveAllChanges(accept: false)
                }
            }
            .disabled(!hasChanges || document.protection != nil)

            Section {
                TextField("Comments.YourName.Placeholder", text: $authorName)
                    .textContentType(.name)
            } header: {
                Text("Comments.YourName")
            } footer: {
                Text("Comments.YourName.Footer")
            }
        }
        .formStyle(.grouped)
    }
}

private struct FormAnswer: View {
    let field: WordFormField
    let apply: (String) -> Bool
    @State private var picture: PhotosPickerItem?
    @State private var draft = ""
    @State private var invalid = false

    var body: some View {
        Group {
            switch field.kind {
            case .picture:
                PhotosPicker(selection: $picture, matching: .images, preferredItemEncoding: .compatible) {
                    Label(field.title, systemImage: "photo")
                }
                .onChange(of: picture) { _, item in
                    guard let item else { return }
                    Task {
                        defer { picture = nil }
                        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
                              let bytes = data.starts(with: [137, 80, 78, 71]) || data.starts(with: [255, 216])
                                ? data : image.pngData() else { invalid = true; return }
                        invalid = !apply(bytes.base64EncodedString())
                    }
                }
            case .checkbox:
                Toggle(field.title, isOn: Binding(get: { field.value == "1" }, set: { invalid = !apply($0 ? "1" : "0") }))
            case .list:
                Picker(field.title, selection: Binding(get: { field.value }, set: { invalid = !apply($0) })) {
                    if !field.options.contains(field.value) { Text(field.value).tag(field.value) }
                    ForEach(field.options, id: \.self) { Text($0).tag($0) }
                }
            default:
                VStack(alignment: .leading) {
                    Text(field.title).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if field.kind == .date {
                            DatePicker(field.title, selection: Binding(
                                get: { formatter.date(from: draft) ?? Date() },
                                set: { draft = formatter.string(from: $0) }
                            ), displayedComponents: .date).labelsHidden()
                        } else {
                            TextField(field.title, text: $draft).onSubmit { invalid = !apply(draft) }
                            if field.kind == .combo {
                                Menu {
                                    ForEach(field.options, id: \.self) { option in Button(option) { draft = option } }
                                } label: { Image(systemName: "chevron.down.circle") }
                            }
                        }
                        Spacer()
                        Button("Common.OK") { invalid = !apply(draft) }
                            .buttonStyle(.borderless)
                            .disabled(draft == field.value)
                    }
                }
            }
        }
        .onChange(of: field.value, initial: true) { _, value in draft = value }
        if invalid { Text(WordFormField.invalid).font(.caption).foregroundStyle(.red) }
    }

    private var formatter: DateFormatter {
        let result = DateFormatter()
        result.locale = Locale(identifier: "en_US_POSIX")
        result.dateFormat = "yyyy-MM-dd"
        return result
    }
}
