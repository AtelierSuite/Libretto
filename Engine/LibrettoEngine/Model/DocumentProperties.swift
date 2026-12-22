import Foundation

struct PropertyDate {
    let date: Date
    let zone: TimeZone

    init?(_ text: String) {
        guard text.utf8.count >= 10, text.utf8.count <= 64, text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let timed = text.count > 10
        let prefix = String(text.prefix(timed ? 19 : 10))
        var suffix = text.dropFirst(prefix.count)
        if suffix.first == "." {
            let digits = suffix.dropFirst().prefix(while: \.isNumber)
            guard !digits.isEmpty else { return nil }
            suffix = suffix.dropFirst(1 + digits.count)
        }
        var seconds = 0
        if !suffix.isEmpty && suffix != "Z" {
            let parts = suffix.dropFirst().split(separator: ":")
            guard suffix.first == "+" || suffix.first == "-", suffix.count == 6, parts.count == 2,
                  parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isNumber) }),
                  let h = Int(parts[0]), let m = Int(parts[1]), h <= 14, m < 60, h < 14 || m == 0 else { return nil }
            seconds = (h * 60 + m) * 60 * (suffix.first == "-" ? -1 : 1)
        }
        guard let timeZone = TimeZone(secondsFromGMT: seconds) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = timed ? "yyyy-MM-dd'T'HH:mm:ss" : "yyyy-MM-dd"
        guard let parsed = formatter.date(from: prefix), formatter.string(from: parsed) == prefix else { return nil }
        date = parsed
        zone = timeZone
    }
}

struct CustomProperty: Equatable, Sendable {
    let name: String
    let type: String
    let index: Int
    let suppliesField: Bool
    var value: String
    var changed = false
    var key: String { name.uppercased() }
    var id: String { "property/custom/\(index)" }
    var kind: WordFormField.Kind? {
        switch type {
        case "lpwstr", "lpstr", "bstr": return .text
        case "bool": return .checkbox
        case "date", "filetime": return PropertyDate(value) == nil ? nil : .date
        case "i4", "int", "r8", "r4": return .number
        default: return nil
        }
    }

    mutating func set(_ input: String) -> Bool {
        switch type {
        case "lpwstr", "lpstr", "bstr": value = input
        case "bool":
            guard input == "1" || input == "0" else { return false }
            value = input == "1" ? "true" : "false"
        case "date", "filetime":
            guard input.utf8.count == 10, PropertyDate(input) != nil, PropertyDate(value) != nil else { return false }
            value = input + value.dropFirst(10)
        case "i4", "int":
            guard let number = Int32(input) else { return false }
            value = String(number)
        case "r8":
            guard let number = Double(input), number.isFinite else { return false }
            value = input
        case "r4":
            guard let number = Float(input), number.isFinite else { return false }
            value = input
        default: return false
        }
        changed = true
        return true
    }
}

extension WordDocument {
    public static var propertiesHeading: String { String(localized: "Properties.Title", bundle: .engine) }

    private static let propertyNames = [
        ("TITLE", "dc:title"), ("SUBJECT", "dc:subject"), ("AUTHOR", "dc:creator"),
        ("KEYWORDS", "cp:keywords"), ("CATEGORY", "cp:category"), ("COMMENTS", "dc:description"),
        ("COMPANY", "Company"), ("MANAGER", "Manager")
    ]

    static let standardPropertyKeys = Set(propertyNames.map { $0.0 } + ["LASTSAVEDBY", "REVNUM", "CREATED", "MODIFIED", "LASTPRINTED"])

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
        let customKeys = Set(customProperties.filter(\.suppliesField).map(\.key))
        for key in fieldProperties.keys.sorted() where !customKeys.contains(key) && !Self.propertyNames.contains(where: { $0.0 == key }) {
            fields.append(WordFormField(id: "property/" + key, title: key, kind: .text,
                                        value: fieldProperties[key] ?? "", locked: true))
        }
        for property in customProperties {
            let kind = property.kind
            let value: String
            switch kind {
            case .checkbox: value = ["true", "1"].contains(property.value.lowercased()) ? "1" : "0"
            case .date: value = String(property.value.prefix(10))
            default: value = property.value
            }
            fields.append(WordFormField(id: property.id, title: property.name, kind: kind ?? .text,
                                        value: value, locked: protection != nil || kind == nil))
        }
        return fields
    }

    public static var picturesHeading: String { String(localized: "Pictures.Title", bundle: .engine) }

    public var pictureFields: [WordFormField] {
        var fields: [WordFormField] = []
        var number = 0
        for paragraph in allParagraphs {
            for (index, run) in paragraph.inlines.enumerated() {
                guard case .image(let image) = run.content, image.object == nil, !image.isStandIn else { continue }
                number += 1
                let prefix = "picture/\(paragraph.id)/\(index)/"
                func field(_ key: String, _ title: String, _ kind: WordFormField.Kind, _ value: String) {
                    fields.append(WordFormField(id: prefix + key, title: "\(number) · \(title)", kind: kind,
                                                value: value, locked: protection != nil))
                }
                if pagesSource?.body?.replaceablePictures.contains(image.pagesPictureKey) == true {
                    field("replace", String(localized: "Pictures.Replace", bundle: .engine), .picture, "")
                }
                field("alt", String(localized: "Pictures.Description", bundle: .engine), .text, image.altText ?? "")
                let address = image.clickRelationshipID.flatMap { id -> String? in
                    if let added = package.addedLinks[id] { return added }
                    guard let link = package.relationships[id], link.type == OOXML.hyperlinkType else { return nil }
                    return link.target
                }
                field("link", String(localized: "Pictures.Link", bundle: .engine), .text, address ?? "")
                field("decorative", String(localized: "Pictures.Decorative", bundle: .engine), .checkbox, image.isDecorative ? "1" : "0")
                field("rotation", String(localized: "Pictures.Rotation", bundle: .engine), .number, String(image.rotation))
                if image.crop.isValid && (pagesSource == nil || pagesSource?.body?.croppablePictures.contains(image.pagesPictureKey) == true) {
                    func percent(_ value: Double) -> String { String((value * 100_000).rounded() / 1_000) }
                    field("cropLeft", String(localized: "Pictures.CropLeft", bundle: .engine), .number, percent(image.crop.left))
                    field("cropTop", String(localized: "Pictures.CropTop", bundle: .engine), .number, percent(image.crop.top))
                    field("cropRight", String(localized: "Pictures.CropRight", bundle: .engine), .number, percent(image.crop.right))
                    field("cropBottom", String(localized: "Pictures.CropBottom", bundle: .engine), .number, percent(image.crop.bottom))
                }
                field("flipH", String(localized: "Pictures.FlipH", bundle: .engine), .checkbox, image.flipsHorizontally ? "1" : "0")
                field("flipV", String(localized: "Pictures.FlipV", bundle: .engine), .checkbox, image.flipsVertically ? "1" : "0")
            }
        }
        return fields
    }

    private mutating func editPicture(_ id: String, value: String) -> Bool {
        let parts = id.split(separator: "/")
        guard protection == nil, parts.count == 4, let target = UUID(uuidString: String(parts[1])),
              let index = Int(parts[2]) else { return false }
        let croppable = pagesSource?.body?.croppablePictures
        let replaceable = pagesSource?.body?.replaceablePictures
        var replacement: (old: String, key: String, media: DocumentPackage.AddedMedia)?
        var oldLink: String?
        var newLink: (String, String)?
        if parts[3] == "link", !value.isEmpty {
            guard !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF }),
                  let url = URL(string: value), let scheme = url.scheme?.lowercased(),
                  (["https", "http"].contains(scheme) && url.host?.isEmpty == false)
                    || (scheme == "mailto" && !url.path.isEmpty) else { return false }
            newLink = (package.unusedRelationshipID(), value)
        }
        func edit(_ blocks: inout [Block]) -> Bool {
            for i in blocks.indices {
                switch blocks[i] {
                case .paragraph(var paragraph) where paragraph.id == target:
                    guard paragraph.inlines.indices.contains(index), case .image(var picture) = paragraph.inlines[index].content,
                          picture.object == nil, !picture.isStandIn else { return false }
                    switch parts[3] {
                    case "replace":
                        guard replaceable?.contains(picture.pagesPictureKey) == true,
                              let data = Data(base64Encoded: value), let media = PagesPicture(data) else { return false }
                        let key = "rIdPicture\(UUID().uuidString)"
                        let ext = media.fileExtension
                        let part = DocumentPackage.AddedMedia(path: "word/media/\(key).\(ext)", data: data,
                                                              fileExtension: ext, contentType: "image/" + ext)
                        replacement = (picture.relationshipID, key, part)
                        picture.pagesOriginalPicture = picture.pagesPictureKey
                        picture.relationshipID = key
                    case "alt":
                        guard !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF }) else { return false }
                        picture.altText = value
                    case "link":
                        oldLink = picture.clickRelationshipID
                        picture.clickRelationshipID = newLink?.0
                        picture.clickLinkEdited = true
                    case "cropLeft", "cropTop", "cropRight", "cropBottom":
                        guard croppable?.contains(picture.pagesPictureKey) != false, picture.crop.isValid,
                              let percent = Double(value), (0...99).contains(percent) else { return false }
                        var crop = picture.crop
                        switch parts[3] {
                        case "cropLeft": crop.left = percent / 100
                        case "cropTop": crop.top = percent / 100
                        case "cropRight": crop.right = percent / 100
                        default: crop.bottom = percent / 100
                        }
                        guard crop.isValid else { return false }
                        picture.applyCrop(crop)
                    case "rotation":
                        guard let angle = Double(value), angle.isFinite else { return false }
                        picture.rotation = angle.truncatingRemainder(dividingBy: 360)
                    case "decorative", "flipH", "flipV":
                        guard value == "1" || value == "0" else { return false }
                        if parts[3] == "decorative" { picture.isDecorative = value == "1" }
                        else if parts[3] == "flipH" { picture.flipsHorizontally = value == "1" }
                        else { picture.flipsVertically = value == "1" }
                    default: return false
                    }
                    let transform = ["rotation", "flipH", "flipV"].contains(parts[3])
                    if let xml = DrawingWriter.updatingPicture(picture, transform: transform) {
                        picture.xml = xml
                    } else {
                        picture.isEdited = true
                    }
                    paragraph.inlines[index].content = .image(picture)
                    blocks[i] = .paragraph(paragraph)
                    return true
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices where edit(&table.rows[row].cells[cell].blocks) {
                            blocks[i] = .table(table)
                            return true
                        }
                    }
                default: break
                }
            }
            return false
        }
        guard edit(&body) else { return false }
        if let replacement {
            package.addedMedia[replacement.key] = replacement.media
            if !allParagraphs.contains(where: { paragraph in
                paragraph.inlines.contains { inline in
                    if case .image(let image) = inline.content { return image.relationshipID == replacement.old }
                    return false
                }
            }) { package.addedMedia[replacement.old] = nil }
        }
        if let oldLink, package.addedLinks[oldLink] != nil, !allParagraphs.contains(where: { paragraph in
            paragraph.inlines.contains { run in
                if run.hyperlink?.relationshipID == oldLink { return true }
                if case .image(let image) = run.content { return image.clickRelationshipID == oldLink }
                return false
            }
        }) {
            package.addedLinks[oldLink] = nil
        }
        if let (id, address) = newLink { package.addedLinks[id] = address }
        return true
    }

    public mutating func editInspectorField(_ id: String, value: String) -> Bool {
        if id.hasPrefix("box/") { return editTextBox(id, value: value) }
        if id.hasPrefix("embedded/") { return editEmbeddedField(id, value: value) }
        if id.hasPrefix("margin/") { return editMargin(id, value: value) }
        if id.hasPrefix("picture/") { return editPicture(id, value: value) }
        guard id.hasPrefix("property/") else { return fillForm(id, value: value) }
        let key = String(id.dropFirst("property/".count))
        guard protection == nil,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF }) else { return false }
        if let index = customProperties.firstIndex(where: { $0.id == id }) {
            guard customProperties[index].set(value) else { return false }
            let property = customProperties[index]
            if property.suppliesField {
                fieldProperties[property.key] = property.value
            }
            return true
        }
        guard Self.propertyNames.contains(where: { $0.0 == key }) else { return false }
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
        if customProperties.contains(where: \.changed) {
            let rel = relationships.values.first { $0.type.hasSuffix("/custom-properties") && !$0.isExternal }
            let path = rel.map { DOCXPaths.resolve($0.target, relativeTo: "") } ?? "docProps/custom.xml"
            if let data = parts[path], let root = try? XMLLite.parse(data) {
                for property in customProperties where property.changed && root.children.indices.contains(property.index) {
                    let node = root.children[property.index]
                    guard node.attribute("name") == property.name, let child = node.children.first,
                          child.name == property.type else { continue }
                    child.setText(property.value)
                }
                if let xml = XMLLite.serialize(root) { parts[path] = Data(xml.utf8) }
            }
        }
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
