import Foundation

public struct WordFormField: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case text, checkbox, list, combo, date, number, picture }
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
        var scan = FormScan(package: package)
        scan.read(body)
        return scan.fields
    }

    @discardableResult
    public mutating func fillForm(_ id: String, value: String) -> Bool {
        guard allowsForms else { return false }
        var scan = FormScan(package: package)
        scan.read(body)
        guard let field = scan.fields.first(where: { $0.id == id }), !field.locked,
              let target = scan.targets[id], let answer = target.answer(value, field: field),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF })
        else { return false }
        var package = package
        var changes = [(target, field, answer)]
        if let binding = target.properties.firstChild(named: "dataBinding") {
            if target.properties.firstChild(named: "repeatingSection") != nil {
                guard let count = Int(answer.raw), let items = target.root.firstChild(named: "sdtContent")?.children,
                      let rows = XMLFormRows(binding, items: items, package: package),
                      rows.resize(count, in: &package) else { return false }
            } else {
                guard let mapping = scan.mappings[id] else { return false }
                var stored = answer.raw
                if field.kind == .checkbox, ["true", "false"].contains(mapping.value.lowercased()) {
                    stored = answer.raw == "1" ? "true" : "false"
                } else if let list = target.properties.firstChild(named: "dropDownList") ?? target.properties.firstChild(named: "comboBox"),
                          let choice = field.options.firstIndex(of: answer.raw) {
                    stored = list.children(named: "listItem")[choice].attribute("value") ?? answer.raw
                } else if let date = target.properties.firstChild(named: "date") {
                    switch date.firstChild(named: "storeMappedDataAs")?.attribute("val") {
                    case "date": break
                    case "dateTime": stored += "T00:00:00Z"
                    default: stored = answer.display
                    }
                }
                for peer in scan.fields where peer.id != id {
                    guard scan.mappings[peer.id]?.key == mapping.key else { continue }
                    guard !peer.locked, let control = scan.targets[peer.id],
                          let replacement = control.mappedAnswer(stored, source: field, answer: answer, field: peer)
                    else { return false }
                    changes.append((control, peer, replacement))
                }
                mapping.write(stored)
                guard let xml = XMLLite.serialize(mapping.root) else { return false }
                package.parts[mapping.path] = Data(xml.utf8)
            }
        }
        if field.kind == .picture {
            guard let media = target.replacePicture(value, in: package) else { return false }
            package.addedMedia[media.id] = media.part
            for (control, _, _) in changes.dropFirst() {
                guard control.attachPicture(media.id) else { return false }
            }
        }
        let styles = styles
        func edit(_ blocks: inout [Block], _ target: FormTarget, _ field: WordFormField, _ answer: FormTarget.Answer) -> Bool {
            for i in blocks.indices {
                switch blocks[i] {
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            if edit(&table.rows[row].cells[cell].blocks, target, field, answer) {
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
                        var result = Array(paragraph.inlines[range])
                        if field.kind == .text, result.contains(where: { !$0.plainText.isEmpty }) {
                            let pieces = FormTarget.replacingText(result.map(\.plainText), with: answer.display)
                            for index in result.indices { result[index].content = .text(pieces[index]) }
                            result.removeAll { $0.plainText.isEmpty }
                        } else {
                            result = answer.display.isEmpty ? [] : [Inline(.text(answer.display), format: format)]
                        }
                        paragraph.inlines.replaceSubrange(range, with: result)
                    } else {
                        guard let xml = target.controlXML(answer, field: field),
                              let refreshed = DOCXReader.formInline(xml, package: package, styles: styles),
                              field.kind != .picture || refreshed.displayImage != nil else { return false }
                        paragraph.inlines[index].content = refreshed.content
                        paragraph.inlines[index].displayRuns = refreshed.displayRuns
                        paragraph.inlines[index].displayImage = refreshed.displayImage
                    }
                    paragraph.originalXML = nil
                    blocks[i] = .paragraph(paragraph)
                    return true
                default: continue
                }
            }
            return false
        }
        var updated = body
        for (control, field, answer) in changes {
            guard edit(&updated, control, field, answer) else { return false }
        }
        body = updated
        self.package = package
        return true
    }
}

private struct XMLFormMapping {
    let path: String
    let root: XMLElement
    let node: XMLElement
    let attribute: String?
    private(set) var records: [XMLElement] = []

    struct Key: Hashable {
        let node: ObjectIdentifier
        let attribute: String?
    }

    var key: Key { Key(node: ObjectIdentifier(node), attribute: attribute) }

    var value: String {
        if let attribute { return node.qualifiedAttributes[attribute] ?? "" }
        return node.text
    }

    func write(_ value: String) {
        if let attribute { node.setAttribute(attribute, value) } else { node.setText(value) }
    }

    init?(_ binding: XMLElement, package: DocumentPackage, section: Bool = false,
          within record: XMLElement? = nil, skipping depth: Int = 0, cached: (String, XMLElement)? = nil) {
        guard let store = binding.attribute("storeItemID")?.lowercased(), !store.isEmpty,
              let xpath = binding.attribute("xpath"), xpath.hasPrefix("/"), xpath.count <= 2048,
              let namespaces = XMLLite.fragment("<map " + (binding.attribute("prefixMappings") ?? "") + "/>", namespaces: [:])
        else { return nil }
        var steps = xpath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        if steps.last == "text()" {
            guard !section else { return nil }
            steps.removeLast()
        }
        let target = steps.last?.first == "@" ? steps.removeLast().dropFirst() : nil
        guard !steps.isEmpty, steps.count <= 64 else { return nil }
        if section && (target != nil || steps.count < 2) { return nil }
        func source() -> (String, XMLElement)? {
            if let record { return ("", record) }
            if let cached { return cached }
            for link in package.relationships.values where !link.isExternal && link.type.hasSuffix("/customXml") {
                let part = DOCXPaths.resolve(link.target, relativeTo: package.documentPath)
                guard part.hasPrefix("customXml/"), part.hasSuffix(".xml"), let data = package.parts[part] else { continue }
                let links = DOCXReader.relationships(at: DOCXPaths.relationshipsPath(for: part), in: package.parts)
                guard let props = links.values.first(where: { !$0.isExternal && $0.type.hasSuffix("/customXmlProps") }),
                      let info = package.parts[DOCXPaths.resolve(props.target, relativeTo: part)],
                      let item = try? XMLLite.parse(info), item.attribute("itemID")?.lowercased() == store,
                      let tree = try? XMLLite.parse(data) else { continue }
                return (part, tree)
            }
            return nil
        }
        guard let (part, tree) = source() else { return nil }
        var current = tree
        for (offset, step) in steps.enumerated().dropFirst(depth) {
            let parts = step.split(separator: "[", omittingEmptySubsequences: false)
            guard parts.count <= 2, let name = parts.first, !name.isEmpty else { return nil }
            let index: Int
            if parts.count == 2 {
                guard parts[1].last == "]", let n = Int(parts[1].dropLast()), n > 0 else { return nil }
                index = n - 1
            } else { index = 0 }
            let names = name.split(separator: ":", omittingEmptySubsequences: false)
            guard names.count <= 2, let local = names.last,
                  let uri = namespaces.sourceNamespaceBinding(forPrefix: names.count == 2 ? String(names[0]) : "") else { return nil }
            let candidates = (offset == 0 ? [tree] : current.children).filter { element in
                let prefix = element.qualifiedName.split(separator: ":")
                return element.name == local && element.sourceNamespaceBinding(forPrefix: prefix.count == 2 ? String(prefix[0]) : "") == uri
            }
            if section, offset == steps.count - 1 {
                guard parts.count == 1, let first = candidates.first else { return nil }
                records = candidates
                current = first
                break
            }
            guard candidates.indices.contains(index), parts.count == 2 || candidates.count == 1 else { return nil }
            current = candidates[index]
        }
        if let target {
            let name = target.split(separator: ":", omittingEmptySubsequences: false)
            guard name.count <= 2, !name.contains(""), let local = name.last,
                  let uri = name.count == 1 ? "" : namespaces.sourceNamespaceBinding(forPrefix: String(name[0])) else { return nil }
            let matches = current.qualifiedAttributes.keys.filter { key in
                guard key != "xmlns", !key.hasPrefix("xmlns:") else { return false }
                let parts = key.split(separator: ":")
                return parts.last == local && (parts.count == 1 ? "" : current.sourceNamespaceBinding(forPrefix: String(parts[0]))) == uri
            }
            guard matches.count == 1 else { return nil }
            attribute = matches.first
        } else {
            guard section || current.children.isEmpty else { return nil }
            attribute = nil
        }
        path = part
        root = tree
        node = current
    }
}

private struct XMLFormRows {
    let section: XMLFormMapping
    let template: [(XMLFormMapping, String)]

    init?(_ binding: XMLElement, items: [XMLElement], package: DocumentPackage) {
        guard let section = XMLFormMapping(binding, package: package, section: true),
              let path = binding.attribute("xpath"), section.records.count == items.count else { return nil }
        let depth = path.split(separator: "/").count
        var fields: [(XMLFormMapping, String)] = []
        for (index, item) in items.enumerated() {
            let record = section.records[index]
            let prefix = path + "[\(index + 1)]"
            fields.removeAll()
            func collect(_ node: XMLElement) -> Bool {
                if node.name != "sdt" { return node.children.allSatisfy(collect) }
                guard let props = node.firstChild(named: "sdtPr"),
                      let body = node.firstChild(named: "sdtContent"), FormTarget.simple(body),
                      let link = props.firstChild(named: "dataBinding"),
                      link.attribute("storeItemID")?.lowercased() == binding.attribute("storeItemID")?.lowercased(),
                      link.attribute("prefixMappings") == binding.attribute("prefixMappings"),
                      let xpath = link.attribute("xpath"), xpath == prefix || xpath.hasPrefix(prefix + "/"),
                      let field = XMLFormMapping(link, package: package, within: record, skipping: depth),
                      props.children.contains(where: { ["text", "checkbox", "date", "dropDownList", "comboBox"].contains($0.name) })
                else { return false }
                let unchecked = ["true", "false"].contains(field.value.lowercased()) ? "false" : "0"
                fields.append((field, props.firstChild(named: "checkbox") == nil ? "" : unchecked))
                return true
            }
            guard item.firstDescendant(atPath: "sdtPr/dataBinding") == nil,
                  let content = item.firstChild(named: "sdtContent"), collect(content), !fields.isEmpty else { return nil }
            let mapped = Dictionary(grouping: fields, by: { ObjectIdentifier($0.0.node) })
            // Never duplicate or discard a record's hidden IDs or unmapped values.
            func covered(_ node: XMLElement) -> Bool {
                let targets = mapped[ObjectIdentifier(node)] ?? []
                for key in node.qualifiedAttributes.keys where key != "xmlns" && !key.hasPrefix("xmlns:") {
                    guard targets.contains(where: { $0.0.attribute == key }) else { return false }
                }
                if node.children.isEmpty { return node.text.isEmpty || targets.contains { $0.0.attribute == nil } }
                return node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && node.children.allSatisfy(covered)
            }
            guard covered(record) else { return nil }
        }
        self.section = section
        template = fields
    }

    func resize(_ count: Int, in package: inout DocumentPackage) -> Bool {
        let records = section.records
        guard count > 0, let last = records.last, let parent = last.parent else { return false }
        if count < records.count {
            for record in records.dropFirst(count) { parent.removeChild(record) }
        } else if count > records.count {
            let extra = count - records.count
            guard extra <= 100, let position = parent.children.firstIndex(where: { $0 === last }) else { return false }
            let originals = template.map { ($0.0, $0.0.value) }
            for (field, value) in template { field.write(value) }
            let xml = XMLLite.serialize(last)
            for (field, value) in originals { field.write(value) }
            guard let xml, xml.utf8.count <= 4_194_304 / extra else { return false }
            for offset in 1...extra {
                guard let copy = try? XMLLite.parse(Data(xml.utf8)) else { return false }
                parent.insertChild(copy, at: position + offset)
            }
        }
        guard let updated = XMLLite.serialize(section.root) else { return false }
        package.parts[section.path] = Data(updated.utf8)
        return true
    }
}

private struct FormScan {
    let package: DocumentPackage
    var fields: [WordFormField] = []
    var targets: [String: FormTarget] = [:]
    var mappings: [String: XMLFormMapping] = [:]
    var stores: [String: (String, XMLElement)] = [:]

    mutating func read(_ blocks: [Block]) {
        collect(blocks)
        guard !mappings.isEmpty else { return }
        let groups = Dictionary(grouping: fields.indices.filter { mappings[fields[$0].id] != nil }) { index in
            mappings[fields[index].id]?.key
        }
        for indices in groups.values where indices.count > 1 {
            if indices.contains(where: { fields[$0].locked })
                || Set(indices.map { fields[$0].kind == .picture }).count > 1 {
                for index in indices { fields[index].locked = true }
            }
        }
    }

    private mutating func collect(_ blocks: [Block]) {
        for block in blocks {
            switch block {
            case .table(let table):
                for row in table.rows { for cell in row.cells { collect(cell.blocks) } }
            case .preserved(let kept) where kept.kind == .contentControl || kept.xml.contains("sdtPr"):
                add(kept.xml, display: kept.displayText, id: kept.id, index: 0, blockControl: true)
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

    mutating func add(_ xml: String, display: String, id: UUID, index: Int, legacy: Fields.Located? = nil,
                      locked: Bool = false, blockControl: Bool = false) {
        let bindings = DOCXPatcher.namespaceBindings(for: xml)
        guard let outer = XMLLite.fragment(xml, namespaces: bindings) else { return }
        let base = "\(id.uuidString)/\(index)/\(xml.hashValue)"
        func controls(in content: XMLElement) -> [XMLElement] {
            var nested: [XMLElement] = []
            func collect(_ node: XMLElement) {
                for child in node.children {
                    if child.name == "sdt" { nested.append(child) }
                    else if ["p", "tbl", "tr", "tc", "hyperlink"].contains(child.name) { collect(child) }
                }
            }
            collect(content)
            return nested
        }
        func visit(_ root: XMLElement, _ key: String, _ title: String, _ inheritedLock: Bool, mappedSection: Bool = false) {
            guard let properties = root.firstChild(named: "sdtPr"), let content = root.firstChild(named: "sdtContent") else { return }
            let repeating = properties.firstChild(named: "repeatingSection") != nil
            let bound = properties.firstChild(named: "dataBinding") != nil
            let requiresMapping = mappedSection || (repeating && bound)
            let restricted = inheritedLock || FormTarget.locked(properties, includeBinding: !repeating)
            var prefix = title
            if let repeatInfo = properties.firstChild(named: "repeatingSection") {
                let items = content.children
                let name = properties.firstChild(named: "alias")?.attribute("val")
                    ?? repeatInfo.firstChild(named: "sectionTitle")?.attribute("val")
                    ?? properties.firstChild(named: "tag")?.attribute("val") ?? "№ \(fields.count + 1)"
                prefix += name + " · "
                let label = String(localized: "Forms.ItemCount", bundle: .engine)
                let fixed = PropertyReader.isOn(repeatInfo.firstChild(named: "doNotAllowInsertDeleteSection")) == true
                let disabled = restricted || mappedSection || fixed || !FormTarget.canResize(items, mapped: bound)
                    || (properties.firstChild(named: "dataBinding").map { XMLFormRows($0, items: items, package: package) == nil } ?? false)
                fields.append(WordFormField(id: key, title: prefix + label, kind: .number,
                                            value: String(items.count), locked: disabled))
                targets[key] = FormTarget(block: id, index: index, legacy: nil, root: root, outer: outer,
                                          properties: properties, bindings: bindings)
            }
            let nested = controls(in: content)
            if nested.isEmpty {
                let nestedPicture = !blockControl && root !== outer && properties.firstChild(named: "picture") != nil
                register(root, outer: outer, properties: properties, bindings: bindings, id: id, index: index,
                         key: key, display: root === outer ? display : HeaderFooterReader.plainText(of: content),
                         legacy: nil, locked: inheritedLock || nestedPicture || (requiresMapping && !bound), prefix: prefix)
            } else {
                for (offset, child) in nested.enumerated() {
                    let number = properties.firstChild(named: "repeatingSection") == nil ? "" : "\(offset + 1) · "
                    visit(child, key + "/\(offset)", prefix + number, restricted, mappedSection: requiresMapping)
                }
            }
        }
        if blockControl || outer.name == "sdt" {
            if outer.name == "tbl" {
                for (offset, control) in controls(in: outer).enumerated() {
                    visit(control, base + "/\(offset)", "", locked)
                }
            } else {
                visit(outer, base, "", locked)
            }
            return
        }
        guard let properties = outer.firstChild(named: legacy == nil ? "sdtPr" : "ffData") else { return }
        register(outer, outer: outer, properties: properties, bindings: bindings, id: id, index: index,
                 key: base, display: display, legacy: legacy, locked: locked, prefix: "")
    }

    mutating func register(_ root: XMLElement, outer: XMLElement, properties: XMLElement, bindings: [String: String],
                           id: UUID, index: Int, key: String, display: String, legacy: Fields.Located?, locked: Bool, prefix: String) {
        func value(_ name: String) -> String? { properties.firstChild(named: name)?.attribute("val") }
        let title = value("alias") ?? value("tag") ?? value("name") ?? "№ \(fields.count + 1)"
        var field = WordFormField(id: key, title: prefix + title, kind: .text, value: display)
        field.locked = locked || FormTarget.locked(properties, includeBinding: false)
        if let binding = properties.firstChild(named: "dataBinding") {
            let supported = ["text", "checkbox", "dropDownList", "comboBox", "date", "picture"]
            if let store = binding.attribute("storeItemID")?.lowercased(),
               let mapping = XMLFormMapping(binding, package: package, cached: stores[store]) {
                stores[store] = (mapping.path, mapping.root)
                mappings[key] = mapping
                if !properties.children.contains(where: { supported.contains($0.name) }) { field.locked = true }
            } else { field.locked = true }
        }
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
            case "date":
                field.kind = .date
                let picture = input.firstChild(named: "format")?.attribute("val") ?? "yyyy-MM-dd"
                if !display.isEmpty, let date = Fields.dateFormatter(picture: picture).date(from: display) {
                    field.value = FormTarget.dateParser().string(from: date)
                }
            case "regular", nil: break
            default: field.locked = true
            }
        } else if properties.firstChild(named: "picture") != nil && legacy == nil {
            field.kind = .picture
            field.value = ""
        } else if legacy != nil || properties.children.contains(where: {
            ["group", "docPartObj", "docPartList", "repeatingSection", "repeatingSectionItem", "citation", "equation"].contains($0.name)
        }) { return }
        if properties.firstChild(named: "showingPlcHdr").flatMap(PropertyReader.isOn) == true { field.value = "" }
        if legacy == nil {
            guard let content = root.firstChild(named: "sdtContent"), root.name == "sdt" else { return }
            if field.kind == .picture {
                if FormTarget.blip(content) == nil { field.locked = true }
            } else if !FormTarget.simple(content) { field.locked = true }
        }
        fields.append(field)
        targets[key] = FormTarget(block: id, index: index, legacy: legacy, root: root, outer: outer, properties: properties, bindings: bindings)
    }
}

private struct FormTarget {
    let block: UUID
    let index: Int
    let legacy: Fields.Located?
    let root: XMLElement
    let outer: XMLElement
    let properties: XMLElement
    let bindings: [String: String]

    struct Answer {
        var raw: String
        var display: String
    }

    static func locked(_ properties: XMLElement, includeBinding: Bool = true) -> Bool {
        ["contentLocked", "sdtContentLocked"].contains(properties.firstChild(named: "lock")?.attribute("val") ?? "")
            || (includeBinding && properties.firstChild(named: "dataBinding") != nil)
            || PropertyReader.isOn(properties.firstChild(named: "enabled")) == false
    }

    static func canResize(_ items: [XMLElement], mapped: Bool = false) -> Bool {
        func safe(_ node: XMLElement) -> Bool {
            switch node.name {
            case "sdtPr":
                return !locked(node, includeBinding: !mapped) && node.firstChild(named: "lock") == nil
                    && !node.children.contains { ["repeatingSection", "picture", "group", "docPartObj", "docPartList"].contains($0.name) }
            case "rPr", "sdtEndPr", "t", "tab", "br": return true
            case "pPr": return node.firstChild(named: "sectPr") == nil && node.firstChild(named: "pPrChange") == nil
            case "tblPr", "tblPrEx", "trPr", "tcPr", "tblGrid":
                return !node.children.contains {
                    $0.name.hasSuffix("Change") || ["ins", "del", "cellIns", "cellDel", "cellMerge", "vMerge"].contains($0.name)
                }
            case "sdt", "sdtContent", "p", "r", "tbl", "tr", "tc": return node.children.allSatisfy(safe)
            default: return false
            }
        }
        return !items.isEmpty && items.allSatisfy {
            $0.name == "sdt" && $0.firstDescendant(atPath: "sdtPr/repeatingSectionItem") != nil
                && $0.firstChild(named: "sdtContent") != nil && safe($0)
        }
    }

    private func resize(_ content: XMLElement, count: Int) -> String? {
        let items = content.children
        let path = properties.firstChild(named: "dataBinding")?.attribute("xpath")
        guard count > 0, Self.canResize(items, mapped: path != nil), let last = items.last else { return nil }
        if count < items.count {
            for item in items.dropFirst(count) { content.removeChild(item) }
        } else if count > items.count {
            guard count - items.count <= 100, let xml = XMLLite.serialize(last),
                  xml.utf8.count <= 4_194_304 / (count - items.count) else { return nil }
            func prepare(_ node: XMLElement) {
                if node.name == "sdtPr" { node.children(named: "id").forEach(node.removeChild) }
                if node.name == "p" || node.name == "tr" {
                    node.setAttribute("paraId", nil)
                    node.setAttribute("textId", nil)
                }
                if node.name == "sdt", let props = node.firstChild(named: "sdtPr"),
                   props.firstChild(named: "repeatingSectionItem") == nil,
                   let body = node.firstChild(named: "sdtContent"), Self.simple(body),
                   PropertyReader.isOn(props.firstChild(named: "showingPlcHdr")) != true {
                    props.firstChild(named: "date")?.setAttribute("fullDate", nil)
                    for list in props.children where list.name == "dropDownList" || list.name == "comboBox" {
                        list.setAttribute("lastValue", nil)
                    }
                    var display = ""
                    if let box = props.firstChild(named: "checkbox") {
                        display = Self.setCheckbox(box, checked: false)
                    }
                    Self.setText(display, in: body)
                }
                node.children.forEach(prepare)
            }
            for index in items.count..<count {
                guard let copy = XMLLite.fragment(xml, namespaces: bindings) else { return nil }
                if let path {
                    let previous = path + "[\(items.count)]"
                    func reindex(_ node: XMLElement) {
                        if node.name == "dataBinding", let xpath = node.attribute("xpath"), xpath.hasPrefix(previous) {
                            node.setWordAttribute("xpath", path + "[\(index + 1)]" + xpath.dropFirst(previous.count))
                        }
                        node.children.forEach(reindex)
                    }
                    reindex(copy)
                }
                prepare(copy)
                content.insertChild(copy, at: content.children.count)
            }
        }
        return serialize()
    }

    static func blip(_ content: XMLElement) -> XMLElement? {
        let paragraph = content.firstChild(named: "p")
        let runs = (paragraph ?? content).children.filter { $0.name != "pPr" }
        guard paragraph == nil || content.children.count == 1,
              runs.count == 1, runs[0].name == "r",
              runs[0].children.filter({ $0.name != "rPr" }).count == 1,
              let drawing = runs[0].firstChild(named: "drawing"), drawing.children.count == 1,
              let frame = drawing.children.first, frame.name == "inline" || frame.name == "anchor",
              let picture = frame.firstDescendant(atPath: "graphic/graphicData/pic/blipFill/blip"),
              picture.attribute("embed")?.isEmpty == false, picture.attribute("link") == nil else { return nil }
        return picture
    }

    func replacePicture(_ input: String, in package: DocumentPackage) -> (id: String, part: DocumentPackage.AddedMedia)? {
        guard let data = Data(base64Encoded: input) else { return nil }
        let ext: String
        if data.count >= 33, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
           data.suffix(8).elementsEqual([73, 69, 78, 68, 174, 66, 96, 130]) { ext = "png" }
        else if data.count >= 12, data.starts(with: [255, 216, 255]), data.suffix(2).elementsEqual([255, 217]) { ext = "jpeg" }
        else if data.count >= 14, data.starts(with: "GIF8".utf8), data.last == 59 { ext = "gif" }
        else { return nil }
        let id = package.unusedRelationshipID()
        var path = "word/media/\(id).\(ext)"
        var suffix = 0
        while package.parts[path] != nil || package.addedMedia.values.contains(where: { $0.path == path }) {
            suffix += 1
            path = "word/media/\(id)-\(suffix).\(ext)"
        }
        guard attachPicture(id) else { return nil }
        return (id, DocumentPackage.AddedMedia(path: path, data: data, fileExtension: ext, contentType: "image/" + ext))
    }

    func attachPicture(_ id: String) -> Bool {
        guard let content = root.firstChild(named: "sdtContent"), let picture = Self.blip(content) else { return false }
        picture.setAttribute("embed", id)
        for list in picture.children(named: "extLst") {
            for item in list.children where item.firstChild(named: "svgBlip") != nil { list.removeChild(item) }
            if list.children.isEmpty { picture.removeChild(list) }
        }
        return true
    }

    static func simple(_ content: XMLElement) -> Bool {
        let paragraphs = content.children(named: "p")
        guard paragraphs.count <= 1, paragraphs.isEmpty || content.children.count == 1 else { return false }
        let parent = paragraphs.first ?? content
        return parent.children.allSatisfy { node in
            node.name == "pPr" || (node.name == "r" && node.children.allSatisfy { ["rPr", "t"].contains($0.name) })
        }
    }

    static func dateParser() -> DateFormatter {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        return parser
    }

    func mappedAnswer(_ stored: String, source: WordFormField, answer: Answer, field: WordFormField) -> Answer? {
        guard (source.kind == .picture) == (field.kind == .picture) else { return nil }
        var input = stored
        switch field.kind {
        case .checkbox:
            if stored.lowercased() == "true" { input = "1" }
            if stored.lowercased() == "false" { input = "0" }
        case .combo, .list:
            let list = properties.firstChild(named: "dropDownList") ?? properties.firstChild(named: "comboBox")
            if let option = list?.children(named: "listItem").first(where: {
                ($0.attribute("value") ?? $0.attribute("displayText")) == stored
            }) {
                input = option.attribute("displayText") ?? stored
            } else if field.kind == .list { return nil }
        case .date:
            if source.kind == .date { input = answer.raw }
            else if stored.hasSuffix("T00:00:00Z") { input = String(stored.dropLast(10)) }
        default: break
        }
        return self.answer(input, field: field)
    }

    func answer(_ input: String, field: WordFormField) -> Answer? {
        let format = properties.firstDescendant(atPath: "textInput/format")?.attribute("val")
        var display = input
        switch field.kind {
        case .picture: display = "\u{FFFC}"
        case .checkbox:
            guard input == "0" || input == "1" else { return nil }
            display = Self.checkboxSymbol(properties.firstChild(named: "checkbox"), checked: input == "1")
        case .list: guard field.options.contains(input) else { return nil }
        case .combo: break
        case .date:
            let parser = Self.dateParser()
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
        if properties.firstChild(named: "repeatingSection") != nil {
            guard let count = Int(answer.raw) else { return nil }
            return resize(content, count: count)
        }
        if let box = properties.firstChild(named: "checkbox") {
            _ = Self.setCheckbox(box, checked: answer.raw == "1")
        }
        if let list = properties.firstChild(named: "dropDownList") ?? properties.firstChild(named: "comboBox") {
            let choice = field.options.firstIndex(of: answer.raw).flatMap { list.children(named: "listItem")[$0].attribute("value") }
            list.setWordAttribute("lastValue", choice ?? answer.raw)
        }
        properties.firstChild(named: "date")?.setWordAttribute("fullDate", answer.raw + "T00:00:00Z")
        let placeholder = PropertyReader.isOn(properties.firstChild(named: "showingPlcHdr")) == true
        properties.children(named: "showingPlcHdr").forEach(properties.removeChild)
        if field.kind != .picture { Self.setText(answer.display, in: content, preserveRuns: field.kind == .text && !placeholder) }
        return serialize()
    }

    private static func checkboxSymbol(_ box: XMLElement?, checked: Bool) -> String {
        let state = box?.firstChild(named: checked ? "checkedState" : "uncheckedState")
        let scalar = state?.attribute("val").flatMap { UInt32($0, radix: 16) }.flatMap(UnicodeScalar.init)
        return scalar.map(String.init) ?? (checked ? "☒" : "☐")
    }

    private static func setCheckbox(_ box: XMLElement, checked: Bool) -> String {
        let prefix = box.qualifiedName.split(separator: ":").dropLast().first.map { String($0) + ":" } ?? ""
        box.children(named: "checked").forEach(box.removeChild)
        box.insertChild(XMLElement(name: "checked", qualifiedName: prefix + "checked", attributes: ["val": checked ? "1" : "0"],
                                   qualifiedAttributes: [prefix + "val": checked ? "1" : "0"]), at: 0)
        return checkboxSymbol(box, checked: checked)
    }

    static func replacingText(_ pieces: [String], with value: String) -> [String] {
        let original = pieces.joined()
        let prefix = zip(original, value).prefix { $0 == $1 }.count
        let old = original.dropFirst(prefix), new = value.dropFirst(prefix)
        let suffix = zip(old.reversed(), new.reversed()).prefix { $0 == $1 }.count
        let start = original.prefix(prefix).unicodeScalars.count
        let end = start + old.dropLast(suffix).unicodeScalars.count
        var insertion = String(new.dropLast(suffix))
        var offset = 0
        return pieces.map { piece in
            let scalars = piece.unicodeScalars
            let next = offset + scalars.count
            defer { offset = next }
            if next < start || offset > end { return piece }
            var text = String(scalars.prefix(max(0, start - offset)))
            if next > start || (start == end && next == start && !piece.isEmpty) {
                text += insertion
                insertion = ""
            }
            text += String(scalars.dropFirst(max(0, end - offset)))
            return text
        }
    }

    private static func setText(_ display: String, in content: XMLElement, preserveRuns: Bool = false) {
        let parent = content.firstChild(named: "p") ?? content
        let runs = parent.children(named: "r")
        if preserveRuns {
            let nodes = runs.flatMap { $0.children(named: "t") }
            if nodes.contains(where: { !$0.text.isEmpty }) {
                let pieces = replacingText(nodes.map(\.text), with: display)
                for (node, piece) in zip(nodes, pieces) where node.text != piece {
                    node.setAttribute("xml:space", "preserve")
                    node.setText(piece)
                }
                return
            }
        }
        let first = runs.first ?? XMLElement.word("r")
        if runs.isEmpty { parent.insertChild(first, at: parent.children.count) }
        for run in runs { run.children(named: "t").forEach(run.removeChild) }
        let text = XMLElement.word("t")
        text.setAttribute("xml:space", "preserve")
        text.setText(display)
        first.insertChild(text, at: first.children.count)
    }

    private func serialize() -> String? {
        XMLLite.serialize(outer, inheritedNamespaces: bindings)
    }
}
