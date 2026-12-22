import Foundation

enum EmbeddedOffice {
    struct Field: Equatable, Sendable {
        var path: String
        var part: String
        var index: Int
        var field: WordFormField
    }

    struct Target {
        var node: XMLElement
        var label: String
        var value: String
        var kind: WordFormField.Kind = .text
        var shared = false
    }

    static func fields(in package: DocumentPackage, ids: [String]) -> [Field] {
        var budget = 32 * 1024 * 1024
        var seen = Set<String>()
        var fields: [Field] = []
        for id in ids {
            guard fields.count < 256, let link = package.relationships[id], !link.isExternal,
                  link.type.hasSuffix("/package") else { continue }
            let path = DOCXPaths.resolve(link.target, relativeTo: package.documentPath)
            guard path.hasPrefix("word/embeddings/"), seen.insert(path).inserted,
                  let data = package.parts[path], let parts = ZipArchive.embeddedParts(data, budget: &budget),
                  let name = path.split(separator: "/").last else { continue }
            for (part, label) in editableParts(parts).prefix(256) {
                guard fields.count < 256, let bytes = parts[part], let root = try? XMLLite.parse(bytes) else { continue }
                let targets = targets(in: root, parts: parts)
                for (index, target) in targets.enumerated() where fields.count < 256 && target.value.utf8.count <= 32_767 {
                    let title = [String(name), label, target.label].filter { !$0.isEmpty }.joined(separator: " · ")
                    let field = WordFormField(id: "embedded/\(id)/\(part)/\(index)", title: title, kind: target.kind, value: target.value)
                    fields.append(Field(path: path, part: part, index: index, field: field))
                }
            }
        }
        return fields
    }

    static func editableParts(_ parts: [String: Data]) -> [(String, String)] {
        let roots = DOCXReader.relationships(at: "_rels/.rels", in: parts)
        guard let main = roots.values.first(where: { !$0.isExternal && $0.type.hasSuffix("/officeDocument") }) else { return [] }
        let path = DOCXPaths.resolve(main.target, relativeTo: "")
        let links = DOCXReader.relationships(at: DOCXPaths.relationshipsPath(for: path), in: parts)
        switch path {
        case "word/document.xml":
            var settings = Set(["word/settings.xml"])
            for link in links.values where link.type.hasSuffix("/settings") && !link.isExternal {
                settings.insert(DOCXPaths.resolve(link.target, relativeTo: path))
            }
            for name in settings {
                guard let data = parts[name] else { continue }
                guard let root = try? XMLLite.parse(data), root.firstChild(named: "documentProtection") == nil,
                      root.firstChild(named: "writeProtection") == nil, root.firstChild(named: "trackRevisions") == nil else { return [] }
            }
            return [(path, "")]
        case "ppt/presentation.xml", "xl/workbook.xml":
            guard let bytes = parts[path], let root = try? XMLLite.parse(bytes),
                  root.firstChild(named: "workbookProtection") == nil, root.firstChild(named: "modifyVerifier") == nil else { return [] }
            let slides = path.hasPrefix("ppt/")
            let items = root.firstChild(named: slides ? "sldIdLst" : "sheets")?.children ?? []
            return items.enumerated().compactMap { index, item in
                guard item.attribute("state") ?? "visible" == "visible", let id = item.qualifiedAttributes["r:id"],
                      let link = links[id], !link.isExternal, link.type.hasSuffix(slides ? "/slide" : "/worksheet") else { return nil }
                let target = DOCXPaths.resolve(link.target, relativeTo: path)
                guard target.hasPrefix(slides ? "ppt/slides/" : "xl/worksheets/") else { return nil }
                return (target, item.attribute("name") ?? "№ \(index + 1)")
            }
        default: return []
        }
    }

    static func targets(in root: XMLElement, parts: [String: Data]) -> [Target] {
        var result: [Target] = []
        if root.name == "worksheet" {
            guard root.firstChild(named: "sheetProtection") == nil, let rows = root.firstChild(named: "sheetData") else { return [] }
            let strings = parts["xl/sharedStrings.xml"].flatMap { try? XMLLite.parse($0) }?.children(named: "si") ?? []
            for row in rows.children(named: "row") where row.attribute("hidden") != "1" {
                for cell in row.children(named: "c") {
                    guard result.count < 256 else { return result }
                    guard let address = cell.attribute("r"), cell.firstChild(named: "f") == nil else { continue }
                    let type = cell.attribute("t") ?? "n"
                    if type == "inlineStr", let node = cell.firstDescendant(atPath: "is/t") {
                        result.append(Target(node: node, label: address, value: node.text))
                    } else if let value = cell.firstChild(named: "v") {
                        if type == "s", let index = Int(value.text), strings.indices.contains(index),
                           let node = strings[index].firstChild(named: "t") {
                            result.append(Target(node: cell, label: address, value: node.text, shared: true))
                        } else if type == "n", Double(value.text)?.isFinite == true {
                            result.append(Target(node: value, label: address, value: value.text, kind: .number))
                        }
                    }
                }
            }
        } else if root.name == "document" || root.name == "sld" {
            func visit(_ node: XMLElement) {
                guard result.count < 256 else { return }
                switch node.name {
                case "sdt", "del", "ins", "fld", "fldSimple", "moveFrom", "moveTo", "AlternateContent": return
                case "p":
                    guard !node.children.contains(where: { $0.firstChild(named: "fldChar") != nil }) else { return }
                    for run in node.children(named: "r") {
                        for text in run.children(named: "t") where result.count < 256 {
                            result.append(Target(node: text, label: "№ \(result.count + 1)", value: text.text))
                        }
                    }
                default: node.children.forEach(visit)
                }
            }
            visit(root)
        }
        return result
    }

    static func updating(_ field: Field, data: Data, value: String) -> Data? {
        var budget = 32 * 1024 * 1024
        guard var parts = ZipArchive.embeddedParts(data, budget: &budget),
              editableParts(parts).contains(where: { $0.0 == field.part }),
              let bytes = parts[field.part], let root = try? XMLLite.parse(bytes) else { return nil }
        let targets = targets(in: root, parts: parts)
        guard targets.indices.contains(field.index) else { return nil }
        let target = targets[field.index]
        guard target.value == field.field.value, target.kind == field.field.kind else { return nil }
        var node = target.node
        if target.shared {
            guard let old = node.firstChild(named: "v") else { return nil }
            let prefix = String(node.qualifiedName.dropLast())
            let inline = XMLElement(name: "is", qualifiedName: prefix + "is", attributes: [:], qualifiedAttributes: [:])
            let text = XMLElement(name: "t", qualifiedName: prefix + "t", attributes: [:], qualifiedAttributes: [:])
            inline.insertChild(text, at: 0)
            node.setAttribute("t", "inlineStr")
            node.replaceChild(old, with: inline)
            node = text
            guard let strings = parts["xl/sharedStrings.xml"].flatMap({ try? XMLLite.parse($0) }) else { return nil }
            strings.setAttribute("count", nil)
            guard let xml = XMLLite.serialize(strings) else { return nil }
            parts["xl/sharedStrings.xml"] = Data(xml.utf8)
        }
        if target.kind == .number {
            guard Double(value)?.isFinite == true, value.utf8.allSatisfy({ "0123456789.eE+-".utf8.contains($0) }) else { return nil }
        } else if root.name != "sld", value.first == " " || value.last == " " {
            node.setAttribute("xml:space", "preserve")
        }
        node.setText(value)
        guard let xml = XMLLite.serialize(root) else { return nil }
        parts[field.part] = Data(xml.utf8)
        if root.name == "worksheet" {
            guard let book = parts["xl/workbook.xml"].flatMap({ try? XMLLite.parse($0) }) else { return nil }
            let calculation: XMLElement
            if let current = book.firstChild(named: "calcPr") {
                calculation = current
            } else {
                let prefix = book.qualifiedName.dropLast(book.name.count)
                calculation = XMLElement(name: "calcPr", qualifiedName: prefix + "calcPr", attributes: [:], qualifiedAttributes: [:])
                let following = ["oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes", "webPublishing", "fileRecoveryPr", "webPublishObjects", "extLst"]
                book.insertChild(calculation, at: book.children.firstIndex { following.contains($0.name) } ?? book.children.count)
            }
            calculation.setAttribute("fullCalcOnLoad", "1")
            guard let workbook = XMLLite.serialize(book) else { return nil }
            parts["xl/workbook.xml"] = Data(workbook.utf8)
        }
        guard let output = try? ZipArchive.archive(entries: parts.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }),
              output.count + parts.values.reduce(0, { $0 + $1.count }) <= 32 * 1024 * 1024 else { return nil }
        return output
    }
}

extension WordDocument {
    public var inspectorFields: [WordFormField] {
        formFields + propertyFields + textBoxFields + embeddedFields + pictureFields + marginFields
    }

    public static var embeddedHeading: String { String(localized: "Embedded.Title", bundle: .engine) }

    public var embeddedFields: [WordFormField] {
        package.embeddedFields.map { stored in
            var field = stored.field
            field.locked = protection != nil
            return field
        }
    }

    mutating func editEmbeddedField(_ id: String, value: String) -> Bool {
        guard protection == nil, value.utf8.count <= 32_767,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xfffe || $0.value == 0xffff }),
              let index = package.embeddedFields.firstIndex(where: { $0.field.id == id }) else { return false }
        let field = package.embeddedFields[index]
        guard let data = package.parts[field.path], let output = EmbeddedOffice.updating(field, data: data, value: value) else { return false }
        package.parts[field.path] = output
        package.embeddedFields[index].field.value = value
        return true
    }
}
