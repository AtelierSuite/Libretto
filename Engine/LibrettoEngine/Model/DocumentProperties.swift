import Foundation

extension WordDocument {
    public static var propertiesHeading: String { String(localized: "Properties.Title", bundle: .engine) }

    private static let propertyNames = [
        ("TITLE", "dc:title"), ("SUBJECT", "dc:subject"), ("AUTHOR", "dc:creator"),
        ("KEYWORDS", "cp:keywords"), ("CATEGORY", "cp:category"), ("COMMENTS", "dc:description"),
        ("COMPANY", "Company"), ("MANAGER", "Manager")
    ]

    public var propertyFields: [WordFormField] {
        let labels = [
            String(localized: "Properties.Name", bundle: .engine), String(localized: "Properties.Subject", bundle: .engine),
            String(localized: "Properties.Author", bundle: .engine), String(localized: "Properties.Keywords", bundle: .engine),
            String(localized: "Properties.Category", bundle: .engine), String(localized: "Properties.Comments", bundle: .engine),
            String(localized: "Properties.Company", bundle: .engine), String(localized: "Properties.Manager", bundle: .engine)
        ]
        var fields = zip(Self.propertyNames, labels).map { entry, title in
            WordFormField(id: "property/" + entry.0, title: title, kind: .text,
                          value: fieldProperties[entry.0] ?? "", locked: protection != nil)
        }
        for key in fieldProperties.keys.sorted() where !Self.propertyNames.contains(where: { $0.0 == key }) {
            fields.append(WordFormField(id: "property/" + key, title: key, kind: .text,
                                        value: fieldProperties[key] ?? "", locked: true))
        }
        return fields
    }

    public mutating func editInspectorField(_ id: String, value: String) -> Bool {
        guard id.hasPrefix("property/") else { return fillForm(id, value: value) }
        let key = String(id.dropFirst("property/".count))
        guard protection == nil, Self.propertyNames.contains(where: { $0.0 == key }),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF }) else { return false }
        fieldProperties[key] = value
        editedProperties.insert(key)
        return true
    }

    func writeProperties(to parts: inout [String: Data]) {
        let settings = package.path(ofPartOfType: OOXML.settingsType).flatMap { parts[$0] }.flatMap { try? XMLLite.parse($0) }
        let anonymous = PropertyReader.isOn(settings?.firstChild(named: "removePersonalInformation")) == true
        let omitDates = PropertyReader.isOn(settings?.firstChild(named: "removeDateAndTime")) == true
        let author = (saveAuthor ?? UserDefaults.standard.string(forKey: Reviewer.nameKey) ?? "").trimmed
        let relationships = DOCXReader.relationships(at: "_rels/.rels", in: parts)
        for (kind, name) in [("core-properties", "core"), ("extended-properties", "app")] {
            let rel = relationships.values.first { $0.type.hasSuffix("/" + kind) && !$0.isExternal }
            let fallback = "docProps/\(name).xml"
            let path = rel.map { DOCXPaths.resolve($0.target, relativeTo: "") } ?? fallback
            let core = name == "core"
            let edits = Self.propertyNames.filter { editedProperties.contains($0.0) && $0.1.contains(":") == core }
            guard !edits.isEmpty || parts[path] != nil && (core || anonymous) else { continue }
            if parts[path] == nil {
                let template = DOCXTemplate.blankPackage()
                if rel == nil {
                    guard let data = parts["_rels/.rels"], let root = try? XMLLite.parse(data),
                          let templateData = template["_rels/.rels"], let defaults = try? XMLLite.parse(templateData),
                          let entry = defaults.children.first(where: { $0.attribute("Target") == fallback }) else { continue }
                    entry.setAttribute("Id", "rId" + UUID().uuidString)
                    root.insertChild(entry, at: root.children.count)
                    guard let xml = XMLLite.serialize(root) else { continue }
                    parts["_rels/.rels"] = Data(xml.utf8)
                }
                let types = "[Content_Types].xml"
                guard let data = parts[types], let root = try? XMLLite.parse(data), let templateData = template[types],
                      let defaults = try? XMLLite.parse(templateData),
                      let entry = defaults.children.first(where: { $0.attribute("PartName") == "/" + fallback }) else { continue }
                if !root.children.contains(where: { $0.attribute("PartName") == "/" + path }) {
                    entry.setAttribute("PartName", "/" + path)
                    root.insertChild(entry, at: root.children.count)
                    guard let xml = XMLLite.serialize(root) else { continue }
                    parts[types] = Data(xml.utf8)
                }
                parts[path] = template[fallback]
            }
            guard let data = parts[path], let root = try? XMLLite.parse(data),
                  root.name == (core ? "coreProperties" : "Properties") else { continue }
            func set(_ qualified: String, _ value: String) {
                let local = String(qualified.split(separator: ":").last ?? "")
                root.children(named: local).forEach(root.removeChild)
                guard !value.isEmpty else { return }
                let node = XMLElement(name: local, qualifiedName: qualified, attributes: [:], qualifiedAttributes: [:])
                if core {
                    node.declareNamespaces(["cp": "http://schemas.openxmlformats.org/package/2006/metadata/core-properties",
                                            "dc": "http://purl.org/dc/elements/1.1/", "dcterms": "http://purl.org/dc/terms/",
                                            "xsi": "http://www.w3.org/2001/XMLSchema-instance"])
                } else { node.declareNamespaces(["": "http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"]) }
                if local == "modified" { node.setAttribute("xsi:type", "dcterms:W3CDTF") }
                node.setText(value)
                root.insertChild(node, at: root.children.count)
            }
            for (key, tag) in edits { set(tag, fieldProperties[key] ?? "") }
            if core {
                if !author.isEmpty { set("cp:lastModifiedBy", author) }
                set("dcterms:modified", omitDates ? "" : Reviewer.now)
                if omitDates { set("dcterms:created", ""); set("cp:lastPrinted", "") }
            }
            if anonymous {
                for tag in core ? ["dc:creator", "cp:lastModifiedBy"] : ["Company", "Manager"] { set(tag, "") }
            }
            if let xml = XMLLite.serialize(root) { parts[path] = Data(xml.utf8) }
        }
    }
}
