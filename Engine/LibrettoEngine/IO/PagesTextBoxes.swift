import Foundation

enum PagesTextBoxes {
    static let tables = [5, 6, 7, 8, 14, 24, 28]

    static func offsets(_ shape: ShapeSpec) -> [Int] {
        var result = [0]
        for (i, paragraph) in (shape.paragraphs ?? []).enumerated() {
            if i > 0 { result.append(result.last! + 1) }
            for run in paragraph.runs { result.append(result.last! + run.text.utf16.count) }
        }
        return result
    }

    static func supports(_ storage: ProtoMessage, shape: ShapeSpec) -> Bool {
        guard shape.formattedParagraphs != nil, !shape.text.isEmpty,
              storage.fields.allSatisfy({ [1, 2, 3, 10].contains($0.number) || tables.contains($0.number) }),
              storage.strings(3).joined().replacingOccurrences(of: "\u{2029}", with: "\n") == shape.text else { return false }
        let boundaries = Set(offsets(shape))
        for field in tables {
            let count = storage.fields.count(where: { $0.number == field })
            if count == 0 { continue }
            guard count == 1, let table = storage.message(field) else { return false }
            let entries = table.messages(1)
            guard entries.count == table.fields.count(where: { $0.number == 1 }),
                  entries.allSatisfy({ boundaries.contains(Int(clamping: $0.uint(1))) }) else { return false }
        }
        return true
    }

    static func normalized(_ image: InlineImage, original: InlineImage) -> InlineImage {
        guard image.pagesTextStorage != nil, case .shape(var shape) = image.object, case .shape(let before) = original.object,
              var paragraphs = shape.formattedParagraphs, let old = before.paragraphs, paragraphs.count == old.count else { return image }
        for i in paragraphs.indices {
            guard paragraphs[i].runs.count == old[i].runs.count else { return image }
            for j in paragraphs[i].runs.indices { paragraphs[i].runs[j].text = old[i].runs[j].text }
        }
        shape.paragraphs = paragraphs
        shape.text = before.text
        var result = image
        result.object = .shape(shape)
        return result
    }

    static func writing(_ shape: ShapeSpec, over original: ShapeSpec, storage: ProtoMessage) throws -> ProtoMessage {
        guard supports(storage, shape: original), shape.formattedParagraphs != nil else { throw IWorkError.notAnIWorkDocument }
        let old = offsets(original), new = offsets(shape)
        guard old.count == new.count else { throw IWorkError.notAnIWorkDocument }
        let mapping = Dictionary(zip(old, new), uniquingKeysWith: { first, _ in first })
        var message = storage
        for field in tables {
            guard var table = storage.message(field) else { continue }
            var entries = table.messages(1)
            var changed = false
            for i in entries.indices {
                let index = Int(clamping: entries[i].uint(1))
                guard let updated = mapping[index] else { throw IWorkError.notAnIWorkDocument }
                if updated != index {
                    entries[i].set(1, .varint(UInt64(updated)))
                    changed = true
                }
            }
            guard changed else { continue }
            table.replace(1, withMessages: entries)
            message.set(field, message: table)
        }
        let breaks = storage.strings(3).joined().filter { $0 == "\u{2029}" || $0 == "\n" }
        var text = ""
        var separators = breaks.makeIterator()
        for (i, paragraph) in (shape.paragraphs ?? []).enumerated() {
            if i > 0 { text.append(separators.next() ?? "\n") }
            text += paragraph.text
        }
        message.set(3, .bytes(Array(text.utf8)[...]))
        return message
    }
}

extension WordDocument {
    public static var textBoxesHeading: String { String(localized: "TextBoxes.Title", bundle: .engine) }

    var pagesBoxes: [UInt64: InlineImage] {
        var result: [UInt64: InlineImage] = [:]
        var seen = Set<UInt64>()
        for case .paragraph(let paragraph) in body {
            for run in paragraph.inlines {
                guard case .image(let image) = run.content, let id = image.pagesTextStorage else { continue }
                result[id] = seen.insert(id).inserted ? image : nil
            }
        }
        return result
    }

    public var textBoxFields: [WordFormField] {
        guard let source = pagesSource?.body else { return [] }
        let originals = source.original?.document.pagesBoxes ?? [:]
        let current = pagesBoxes
        var fields: [WordFormField] = []
        var count = 0
        for case .paragraph(let paragraph) in body {
            for run in paragraph.inlines {
                guard case .image(let image) = run.content, let id = image.pagesTextStorage,
                      id != source.storage, originals[id] != nil, current[id] != nil,
                      case .shape(let shape) = image.object, let paragraphs = shape.formattedParagraphs else { continue }
                count += 1
                for (p, line) in paragraphs.enumerated() {
                    for (r, part) in line.runs.enumerated() {
                        let suffix = paragraphs.count > 1 || line.runs.count > 1 ? " · \(p + 1).\(r + 1)" : ""
                        fields.append(WordFormField(id: "box/\(id)/\(p)/\(r)", title: "№ \(count)" + suffix, kind: .text,
                                                    value: part.text, locked: protection != nil))
                    }
                }
            }
        }
        return fields
    }

    mutating func editTextBox(_ key: String, value: String) -> Bool {
        let parts = key.split(separator: "/")
        guard protection == nil, let source = pagesSource?.body, parts.count == 4,
              let id = UInt64(parts[1]), let p = Int(parts[2]), let r = Int(parts[3]),
              id != source.storage, source.original?.document.pagesBoxes[id] != nil, pagesBoxes[id] != nil,
              !value.trimmed.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0x2029 || $0.value == 0xfffc })
        else { return false }
        for i in body.indices {
            guard case .paragraph(var paragraph) = body[i] else { continue }
            for j in paragraph.inlines.indices {
                guard case .image(var image) = paragraph.inlines[j].content, image.pagesTextStorage == id,
                      case .shape(var shape) = image.object, var lines = shape.formattedParagraphs,
                      lines.indices.contains(p), lines[p].runs.indices.contains(r) else { continue }
                lines[p].runs[r].text = value
                shape.paragraphs = lines
                shape.text = lines.map(\.text).joined(separator: "\n")
                image.object = .shape(shape)
                paragraph.inlines[j].content = .image(image)
                body[i] = .paragraph(paragraph)
                return true
            }
        }
        return false
    }
}
