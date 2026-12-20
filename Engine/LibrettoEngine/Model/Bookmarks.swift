import Foundation

extension WordDocument {
    public var nextBookmarkID: String {
        let ids = Set(allParagraphs.flatMap(\.inlines).compactMap { BookmarkAnchors.marker($0)?.id })
        var id = 0
        while ids.contains(String(id)) { id += 1 }
        return String(id)
    }

    @discardableResult
    public mutating func changeBookmark(_ name: String, to replacement: String?) -> Bool {
        guard protection == nil else { return false }
        let markers = allParagraphs.flatMap(\.inlines).compactMap(BookmarkAnchors.marker)
        guard let id = markers.first(where: { $0.name == name })?.id else { return false }
        if let replacement {
            guard !replacement.isEmpty, BookmarkAnchors.validName(replacement) == replacement,
                  !markers.contains(where: { $0.name?.lowercased() == replacement.lowercased() && $0.id != id }) else { return false }
        }
        func update(_ blocks: inout [Block]) {
            for index in blocks.indices {
                switch blocks[index] {
                case .paragraph(var paragraph):
                    if let replacement {
                        BookmarkAnchors.rename(&paragraph.inlines, id: id, name: name, to: replacement)
                    } else {
                        paragraph.inlines.removeAll { BookmarkAnchors.marker($0)?.id == id }
                    }
                    blocks[index] = .paragraph(paragraph)
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices { update(&table.rows[row].cells[cell].blocks) }
                    }
                    blocks[index] = .table(table)
                case .preserved: break
                }
            }
        }
        update(&body)
        return true
    }
}

extension BookmarkAnchors {
    public static var invalid: String { String(localized: "Bookmarks.Invalid", bundle: .engine) }
    public static var go: String { String(localized: "Bookmarks.Go", bundle: .engine) }
    public static var reference: String { String(localized: "Bookmarks.Reference", bundle: .engine) }
    public static var title: String { String(localized: "Bookmarks.Title", bundle: .engine) }
    public static var add: String { String(localized: "Bookmarks.Add", bundle: .engine) }
    public static var renameTitle: String { String(localized: "Bookmarks.Rename", bundle: .engine) }
    public static var deleteTitle: String { String(localized: "Bookmarks.Delete", bundle: .engine) }
    public static var linkTitle: String { String(localized: "Bookmarks.Link", bundle: .engine) }

    fileprivate static func rename(_ runs: inout [Inline], id: String, name: String, to replacement: String) {
        for index in runs.indices {
            if let mark = marker(runs[index]), mark.id == id, mark.isStart,
               case .paragraphChild(let xml, let display) = runs[index].content {
                let updated = xml.replacingOccurrences(of: "name=\"\(XMLLite.escape(name))\"", with: "name=\"\(replacement)\"")
                runs[index].content = .paragraphChild(xml: updated, display: display)
            }
            if var link = runs[index].hyperlink, link.anchor == name, link.relationshipID == nil {
                link.anchor = replacement
                link.attributesXML = link.attributesXML.replacingOccurrences(of: "anchor=\"\(XMLLite.escape(name))\"", with: "anchor=\"\(replacement)\"")
                runs[index].hyperlink = link
            }
            if case .paragraphChild(let xml, let display) = runs[index].content, xml.contains("fldSimple") {
                let namespaces = DOCXPatcher.namespaceBindings(for: xml)
                if let node = XMLLite.fragment(xml, namespaces: namespaces), node.name == "fldSimple",
                   let code = node.attribute("instr"), let updated = renamedCode(code, name: name, to: replacement) {
                    node.setAttribute("instr", updated)
                    if let text = XMLLite.serialize(node) { runs[index].content = .paragraphChild(xml: text, display: display) }
                }
            }
        }
        for field in Fields.fields(in: runs) {
            guard let code = renamedCode(field.code, name: name, to: replacement) else { continue }
            var remaining = code
            for index in (field.begin + 1)..<(field.separator ?? field.end) {
                guard case .code? = Fields.part(of: runs[index]) else { continue }
                runs[index].content = .runChild(xml: "<w:instrText xml:space=\"preserve\">\(XMLLite.escape(remaining))</w:instrText>", display: nil)
                remaining = ""
            }
        }
    }

    private static func renamedCode(_ code: String, name: String, to replacement: String) -> String? {
        let words = Fields.words(code)
        guard let command = words.first?.uppercased() else { return nil }
        let target: Int
        switch command {
        case "REF", "PAGEREF", "NOTEREF": target = 1
        case "HYPERLINK":
            guard let flag = words.firstIndex(where: { $0.lowercased() == "\\l" }) else { return nil }
            target = flag + 1
        default: return nil
        }
        guard words.indices.contains(target), words[target] == name else { return nil }
        let tokens = code.matches(of: #/"[^"]*"|[^\s"]+/#)
        guard tokens.indices.contains(target) else { return nil }
        var updated = code
        updated.replaceSubrange(tokens[target].range, with: replacement)
        return updated
    }
}
