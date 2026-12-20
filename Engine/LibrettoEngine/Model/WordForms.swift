import Foundation

public struct WordFormField: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case text, checkbox, list, combo, date, number }
    public static var heading: String { String(localized: "Forms.Title", bundle: .engine) }
    public static var invalid: String { String(localized: "Forms.Invalid", bundle: .engine) }

    public var id: String
    public var title: String
    public var kind: Kind
    public var value: String
    public var options: [String] = []
    public var limit = 0
    public var locked = false
}

extension WordDocument {
    public var formFields: [WordFormField] {
        var scan = FormScan()
        scan.read(body)
        return scan.fields
    }

    @discardableResult
    public mutating func fillForm(_ id: String, value: String) -> Bool {
        guard allowsForms else { return false }
        var scan = FormScan()
        scan.read(body)
        guard let field = scan.fields.first(where: { $0.id == id }), !field.locked,
              let target = scan.targets[id], let answer = target.answer(value, field: field),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF })
        else { return false }
        let styles = styles, package = package
        func edit(_ blocks: inout [Block]) -> Bool {
            for i in blocks.indices {
                switch blocks[i] {
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            if edit(&table.rows[row].cells[cell].blocks) {
                                blocks[i] = .table(table)
                                return true
                            }
                        }
                    }
                case .preserved(var block) where block.id == target.block:
                    guard let xml = target.controlXML(answer, field: field),
                          let refreshed = DOCXReader.formContent(xml, package: package, styles: styles) else { return false }
                    block.xml = xml
                    block.displayText = refreshed.displayText
                    block.content = refreshed.content
                    blocks[i] = .preserved(block)
                    return true
                case .paragraph(var paragraph) where paragraph.id == target.block:
                    let index = target.index
                    if let legacy = target.legacy {
                        guard let xml = target.legacyXML(answer, field: field),
                              let separator = legacy.separator else { return false }
                        paragraph.inlines[index].content = .runChild(xml: xml, display: nil)
                        let range = (separator + 1)..<legacy.end
                        let format = paragraph.inlines[range].first?.format ?? paragraph.inlines[index].format
                        let result = answer.display.isEmpty ? [] : [Inline(.text(answer.display), format: format)]
                        paragraph.inlines.replaceSubrange(range, with: result)
                    } else {
                        guard let xml = target.controlXML(answer, field: field) else { return false }
                        paragraph.inlines[index].content = .paragraphChild(xml: xml, display: answer.display)
                        paragraph.inlines[index].displayRuns = nil
                    }
                    paragraph.originalXML = nil
                    blocks[i] = .paragraph(paragraph)
                    return true
                default: continue
                }
            }
            return false
        }
        return edit(&body)
    }
}

private struct FormScan {
    var fields: [WordFormField] = []
    var targets: [String: FormTarget] = [:]

    mutating func read(_ blocks: [Block]) {
        for block in blocks {
            switch block {
            case .table(let table):
                for row in table.rows { for cell in row.cells { read(cell.blocks) } }
            case .preserved(let kept) where kept.kind == .contentControl:
                add(kept.xml, display: kept.displayText, id: kept.id, index: 0)
            case .paragraph(let paragraph):
                let runs = paragraph.inlines
                var hasLegacy = false
                for (index, inline) in runs.enumerated() {
                    switch inline.content {
                    case .paragraphChild(let xml, _) where xml.contains("sdt"):
                        add(xml, display: inline.plainText, id: paragraph.id, index: index)
                    case .runChild(let xml, _) where xml.contains("ffData"): hasLegacy = true
                    default: break
                    }
                }
                guard hasLegacy else { continue }
                for field in Fields.fields(in: runs) {
                    guard case .runChild(let xml, let shown) = runs[field.begin].content, xml.contains("ffData"),
                          let separator = field.separator else { continue }
                    let result = runs[(separator + 1)..<field.end]
                    let safe = result.allSatisfy { if case .text = $0.content { return $0.revision == nil }; return false }
                    add(xml, display: shown ?? result.map(\.plainText).joined(), id: paragraph.id, index: field.begin,
                        legacy: field, locked: !safe || Fields.isLocked(runs[field.begin]))
                }
            default: break
            }
        }
    }

    mutating func add(_ xml: String, display: String, id: UUID, index: Int, legacy: Fields.Located? = nil, locked: Bool = false) {
        let bindings = DOCXPatcher.namespaceBindings(for: xml)
        guard let root = XMLLite.fragment(xml, namespaces: bindings),
              let properties = root.firstChild(named: legacy == nil ? "sdtPr" : "ffData") else { return }
        func value(_ name: String) -> String? { properties.firstChild(named: name)?.attribute("val") }
        let title = value("alias") ?? value("tag") ?? value("name") ?? "№ \(fields.count + 1)"
        let key = "\(id.uuidString)/\(index)/\(xml.hashValue)"
        var field = WordFormField(id: key, title: title, kind: .text, value: display)
        field.locked = locked || ["contentLocked", "sdtContentLocked"].contains(value("lock") ?? "")
            || properties.firstChild(named: "dataBinding") != nil || PropertyReader.isOn(properties.firstChild(named: "enabled")) == false
        if let box = properties.firstChild(named: "checkbox") ?? properties.firstChild(named: "checkBox") {
            field.kind = .checkbox
            field.value = PropertyReader.isOn(box.firstChild(named: "checked") ?? box.firstChild(named: "default")) == true ? "1" : "0"
        } else if let list = properties.firstChild(named: "dropDownList") ?? properties.firstChild(named: "comboBox") {
            field.kind = list.name == "comboBox" ? .combo : .list
            field.options = list.children(named: "listItem").map { $0.attribute("displayText") ?? $0.attribute("value") ?? "" }
        } else if let list = properties.firstChild(named: "ddList") {
            field.kind = .list
            field.options = list.children(named: "listEntry").compactMap { $0.attribute("val") }
            if let choice = (list.firstChild(named: "result") ?? list.firstChild(named: "default"))?.attribute("val").flatMap(Int.init),
               field.options.indices.contains(choice) { field.value = field.options[choice] }
        } else if let date = properties.firstChild(named: "date") {
            field.kind = .date
            field.value = String((date.attribute("fullDate") ?? "").prefix(10))
        } else if let input = properties.firstChild(named: "textInput") {
            field.limit = min(32767, max(0, input.firstChild(named: "maxLength")?.attribute("val").flatMap(Int.init) ?? 0))
            switch input.firstChild(named: "type")?.attribute("val") {
            case "number": field.kind = .number
            case "date": field.kind = .date
            case "regular", nil: break
            default: field.locked = true
            }
        } else if legacy != nil || properties.children.contains(where: {
            ["picture", "group", "docPartObj", "docPartList", "repeatingSection", "repeatingSectionItem", "citation", "equation"].contains($0.name)
        }) { return }
        if properties.firstChild(named: "showingPlcHdr").flatMap(PropertyReader.isOn) == true { field.value = "" }
        if legacy == nil {
            guard let content = root.firstChild(named: "sdtContent"), root.name == "sdt" else { return }
            if !FormTarget.simple(content) { field.locked = true }
        }
        fields.append(field)
        targets[key] = FormTarget(block: id, index: index, legacy: legacy, root: root, properties: properties, bindings: bindings)
    }
}

private struct FormTarget {
    let block: UUID
    let index: Int
    let legacy: Fields.Located?
    let root: XMLElement
    let properties: XMLElement
    let bindings: [String: String]

    struct Answer {
        var raw: String
        var display: String
    }

    static func simple(_ content: XMLElement) -> Bool {
        let paragraphs = content.children(named: "p")
        guard paragraphs.count <= 1, paragraphs.isEmpty || content.children.count == 1 else { return false }
        let parent = paragraphs.first ?? content
        return parent.children.allSatisfy { node in
            node.name == "pPr" || (node.name == "r" && node.children.allSatisfy { ["rPr", "t"].contains($0.name) })
        }
    }

    func answer(_ input: String, field: WordFormField) -> Answer? {
        let format = properties.firstDescendant(atPath: "textInput/format")?.attribute("val")
        var display = input
        switch field.kind {
        case .checkbox:
            guard input == "0" || input == "1" else { return nil }
            let checked = input == "1"
            let state = properties.firstChild(named: "checkbox")?.firstChild(named: checked ? "checkedState" : "uncheckedState")
            let scalar = state?.attribute("val").flatMap { UInt32($0, radix: 16) }.flatMap(UnicodeScalar.init)
            display = scalar.map(String.init) ?? (checked ? "☒" : "☐")
        case .list: guard field.options.contains(input) else { return nil }
        case .combo: break
        case .date:
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = "yyyy-MM-dd"
            guard let date = parser.date(from: input), parser.string(from: date) == input else { return nil }
            display = Fields.date(date, picture: properties.firstDescendant(atPath: "date/dateFormat")?.attribute("val") ?? format ?? "yyyy-MM-dd")
        case .number:
            guard let number = Double(input), number.isFinite else { return nil }
            if let format, !format.isEmpty, format.count < 64, format.allSatisfy({ "0#.,%".contains($0) }) {
                let formatter = NumberFormatter()
                formatter.positiveFormat = format
                display = formatter.string(from: NSNumber(value: number)) ?? input
            }
        case .text:
            switch format?.lowercased() {
            case "uppercase": display = input.uppercased()
            case "lowercase": display = input.lowercased()
            case "first capital": display = Fields.text(input, "FirstCap")
            case "title case": display = Fields.text(input, "Caps")
            default: break
            }
        }
        guard field.limit == 0 || display.utf16.count <= field.limit else { return nil }
        return Answer(raw: input, display: display)
    }

    func legacyXML(_ answer: Answer, field: WordFormField) -> String? {
        if let box = properties.firstChild(named: "checkBox") {
            box.children(named: "checked").forEach(box.removeChild)
            box.insertChild(.word("checked", ["val": answer.raw]), at: box.children.count)
        }
        if let list = properties.firstChild(named: "ddList"), let choice = field.options.firstIndex(of: answer.raw) {
            list.children(named: "result").forEach(list.removeChild)
            list.insertChild(.word("result", ["val": String(choice)]), at: 0)
        }
        return serialize()
    }

    func controlXML(_ answer: Answer, field: WordFormField) -> String? {
        guard let content = root.firstChild(named: "sdtContent") else { return nil }
        if let box = properties.firstChild(named: "checkbox") {
            let prefix = box.qualifiedName.split(separator: ":").dropLast().first.map { String($0) + ":" } ?? ""
            box.children(named: "checked").forEach(box.removeChild)
            box.insertChild(XMLElement(name: "checked", qualifiedName: prefix + "checked", attributes: ["val": answer.raw],
                                       qualifiedAttributes: [prefix + "val": answer.raw]), at: 0)
        }
        if let list = properties.firstChild(named: "dropDownList") ?? properties.firstChild(named: "comboBox") {
            let choice = field.options.firstIndex(of: answer.raw).flatMap { list.children(named: "listItem")[$0].attribute("value") }
            list.setWordAttribute("lastValue", choice ?? answer.raw)
        }
        properties.firstChild(named: "date")?.setWordAttribute("fullDate", answer.raw + "T00:00:00Z")
        properties.children(named: "showingPlcHdr").forEach(properties.removeChild)
        let parent = content.firstChild(named: "p") ?? content
        let runs = parent.children(named: "r")
        let first = runs.first ?? XMLElement.word("r")
        if runs.isEmpty { parent.insertChild(first, at: parent.children.count) }
        for run in runs { run.children(named: "t").forEach(run.removeChild) }
        let text = XMLElement.word("t")
        text.setAttribute("xml:space", "preserve")
        text.setText(answer.display)
        first.insertChild(text, at: first.children.count)
        return serialize()
    }

    private func serialize() -> String? {
        XMLLite.serialize(root, inheritedNamespaces: bindings)
    }
}
