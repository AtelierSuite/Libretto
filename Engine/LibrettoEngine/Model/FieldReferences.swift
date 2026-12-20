import Foundation

extension FieldEnvironment {
    public mutating func useReferences(in document: WordDocument) {
        properties = document.fieldProperties
        wordCount = document.wordCount
        characterCount = document.characterCount
        var notePages: [String: Int] = [:]
        if !NoteNumbering.pageSeries(in: document).group.isEmpty {
            for paragraph in document.allParagraphs {
                for note in NoteNumbering.references(in: [.paragraph(paragraph)]) {
                    notePages["\(note.kind.rawValue):\(note.id)"] = pageOfParagraph(paragraph.id)
                }
            }
        }
        let notes = NoteNumbering.numbers(in: document, pages: notePages)
        var counter = ListCounter(styles: document.styles, numbering: document.numbering)
        var open: [String: String] = [:]
        var numbers: [UUID: ListCounter.NumberReference] = [:]
        var targets: [String: UUID] = [:]
        var markPages: [String: Int] = [:]
        var styled: [String: [(order: Int, value: String)]] = [:]
        for (order, paragraph) in document.allParagraphs.enumerated() {
            paragraphOrder[paragraph.id] = order
            _ = counter.label(for: paragraph.properties)
            numbers[paragraph.id] = counter.currentReference
            if let id = paragraph.properties.styleID {
                var keys = Set([id.lowercased()])
                if let name = document.styles.styles[id]?.name { keys.insert(name.lowercased()) }
                if let level = document.styles.headingLevel(ofStyle: id) { keys.insert(String(level)) }
                for key in keys { styled[key, default: []].append((order, paragraph.plainText)) }
            }
            for inline in paragraph.inlines {
                if let marker = BookmarkAnchors.marker(inline) {
                    if let name = marker.name {
                        open[marker.id] = name
                        markPages[name] = pageOfParagraph(paragraph.id)
                        bookmarkOrder[name] = order
                        targets[name] = paragraph.id
                    } else { open[marker.id] = nil }
                }
                if case .note(let note) = inline.content {
                    for name in open.values where bookmarkNotes[name] == nil {
                        bookmarkNotes[name] = notes["\(note.kind.rawValue):\(note.id)"]
                    }
                }
            }
        }
        referenceNumber = { [numbering = document.numbering] name, source, mode, suppressText in
            guard let id = targets[name], let target = numbers[id] else { return nil }
            return target.label(in: numbering, relativeTo: mode == "\\r" ? numbers[source] : nil,
                                full: mode != "\\n", suppressText: suppressText)
        }
        let previous = pageOfBookmark
        pageOfBookmark = { previous($0) ?? markPages[$0] }
        let order = paragraphOrder
        styleReference = { name, paragraph, fromEnd in
            guard let matches = styled[name.lowercased()], let index = order[paragraph] else { return nil }
            if fromEnd { return matches.last?.value }
            return matches.last(where: { $0.order < index })?.value ?? matches.first(where: { $0.order > index })?.value
        }
    }
}

extension WordDocument {
    public static var refreshFieldsTitle: String { String(localized: "Fields.Refresh", bundle: .engine) }

    @discardableResult
    public mutating func refreshFields(pages: [UUID: Int], count: Int, fileName: String?) -> Bool {
        guard protection == nil else { return false }
        var environment = FieldEnvironment(pageOfParagraph: { pages[$0] }, pageCount: count, fileName: fileName)
        environment.useReferences(in: self)
        return refreshFields(environment: environment)
    }

    @discardableResult
    public mutating func refreshFields(environment: FieldEnvironment) -> Bool {
        guard protection == nil else { return false }
        let original = body
        body = Fields.update(body, environment: environment)
        TableOfContents.refresh(&self, environment: environment)
        return body != original
    }
}
