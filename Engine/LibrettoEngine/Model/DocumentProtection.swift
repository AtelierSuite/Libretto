import Foundation

public struct DocumentProtection: Equatable, Sendable {
    public enum Mode: String, Sendable { case readOnly, comments, trackedChanges, forms, recommended }
    public let mode: Mode
    public let requiresPassword: Bool

    init?(_ settings: XMLElement?) {
        if let restriction = settings?.firstChild(named: "documentProtection"),
           ["1", "true", "on"].contains(restriction.attribute("enforcement") ?? ""),
           let edit = restriction.attribute("edit"), edit != "none" {
            mode = Mode(rawValue: edit) ?? .readOnly
            requiresPassword = restriction.attributes.keys.contains {
                ["hash", "hashvalue", "salt", "saltvalue", "password"].contains($0.lowercased())
            }
        } else if let write = settings?.firstChild(named: "writeProtection"),
                  ["1", "true", "on"].contains(write.attribute("recommended") ?? "") {
            mode = .recommended
            requiresPassword = false
        } else { return nil }
    }

    public var label: String {
        switch mode {
        case .comments: return String(localized: "Protection.Comments", bundle: .engine)
        case .forms: return String(localized: "Protection.Forms", bundle: .engine)
        case .trackedChanges: return String(localized: "Protection.Tracking", bundle: .engine)
        case .recommended: return String(localized: "Protection.Recommended", bundle: .engine)
        case .readOnly: return String(localized: "Protection.ReadOnly", bundle: .engine)
        }
    }

    public var action: String {
        mode == .recommended ? String(localized: "Protection.Edit", bundle: .engine)
            : String(localized: "Protection.Stop", bundle: .engine)
    }
}

extension WordDocument {
    public enum ProtectedEdit: Equatable { case typing, table, comment, form(String, String), stop, other }

    public var allowsForms: Bool { protection == nil || protection?.mode == .forms }
    public var allowsComments: Bool {
        protection == nil || protection?.mode == .comments || protection?.mode == .trackedChanges
    }

    public var allowsTyping: Bool {
        guard let protection else { return true }
        if protection.mode == .trackedChanges { return true }
        if protection.mode == .forms && (pageSetup.formProtected == false || body.contains(where: {
            if case .paragraph(let paragraph) = $0 { return paragraph.section?.formProtected == false }
            return false
        })) { return true }
        return !permissionIDs.isEmpty
    }

    private var permissionIDs: Set<String> {
        var starts: Set<String> = [], ends: Set<String> = [], invalid: Set<String> = []
        for paragraph in allParagraphs {
            for inline in paragraph.inlines {
                guard case .paragraphChild(let xml, _) = inline.content, xml.contains("perm"),
                      let marker = Self.permission(xml) else { continue }
                if marker.boundary == .restricted {
                    invalid.insert(marker.id)
                } else if marker.boundary == .start {
                    if !starts.insert(marker.id).inserted { invalid.insert(marker.id) }
                } else if !starts.contains(marker.id) || !ends.insert(marker.id).inserted {
                    invalid.insert(marker.id)
                }
            }
        }
        return ends.subtracting(invalid)
    }

    @discardableResult
    public mutating func stopProtection() -> Bool {
        guard let protection, !protection.requiresPassword else { return false }
        if protection.mode != .recommended {
            guard let path = package.path(ofPartOfType: OOXML.settingsType), let data = package.parts[path],
                  let settings = try? XMLLite.parse(data) else { return false }
            settings.children(named: "documentProtection").forEach(settings.removeChild)
            guard let xml = XMLLite.serialize(settings) else { return false }
            package.parts[path] = Data(xml.utf8)
        }
        self.protection = nil
        unsupportedFeatures.features.remove(.editingRestrictions)
        return true
    }

    public func permits(_ next: WordDocument, edit: ProtectedEdit) -> Bool {
        guard let protection else { return true }
        if edit == .stop {
            var expected = self
            return expected.stopProtection() && expected == next
        }
        if case .form(let id, let value) = edit {
            var expected = self
            return expected.fillForm(id, value: value) && expected == next
        }
        var expected = self
        expected.body = next.body
        if edit == .comment { expected.comments = next.comments }
        guard expected == next else { return false }
        if edit == .comment {
            return allowsComments && protectedBlocks(comments: true) == next.protectedBlocks(comments: true)
        }
        guard edit == .typing || edit == .table else { return false }
        if protection.mode == .trackedChanges {
            return edit == .typing && next.trackRevisions && Self.trackedBase(next.body) == Self.trackedBase(body)
        }
        return allowsTyping && protectedBlocks() == next.protectedBlocks()
    }

    private static func trackedBase(_ blocks: [Block]) -> [Block] {
        var result: [Block] = []
        var joined: [Inline] = []
        for (index, block) in blocks.enumerated() {
            switch block {
            case .paragraph(var paragraph):
                for var inline in paragraph.inlines {
                    if inline.revision?.kind == .insertion { continue }
                    if inline.revision?.kind == .deletion && inline.revision?.attributesXML.isEmpty == true {
                        inline.revision = nil
                    }
                    joined.append(inline)
                }
                if paragraph.markRevision?.kind == .insertion, paragraph.section == nil,
                   paragraph.leadingXML.isEmpty, index + 1 < blocks.count, case .paragraph = blocks[index + 1] { continue }
                if paragraph.markRevision?.kind == .deletion && paragraph.markRevision?.attributesXML.isEmpty == true {
                    paragraph.markRevision = nil
                }
                paragraph.inlines = InlineNormalizer.normalized(joined)
                joined.removeAll(keepingCapacity: true)
                result.append(.paragraph(paragraph))
            case .table(var table):
                for row in table.rows.indices {
                    for cell in table.rows[row].cells.indices {
                        let content = table.rows[row].cells[cell].blocks
                        table.rows[row].cells[cell].blocks = trackedBase(content)
                    }
                }
                result.append(.table(table))
            case .preserved: result.append(block)
            }
        }
        return result
    }

    private enum PermissionBoundary { case start, end, restricted }

    private static func permission(_ xml: String) -> (id: String, boundary: PermissionBoundary)? {
        guard let marker = XMLLite.fragment(xml, namespaces: DOCXPatcher.namespaceBindings(for: xml)),
              let id = marker.attribute("id"), !id.isEmpty else { return nil }
        if marker.name == "permEnd" { return (id, .end) }
        guard marker.name == "permStart" else { return nil }
        let everyone = marker.attribute("edGrp") == "everyone" && marker.attribute("ed") == nil
            && marker.attribute("colFirst") == nil && marker.attribute("colLast") == nil
        return (id, everyone ? .start : .restricted)
    }

    private func protectedBlocks(comments: Bool = false) -> [Block] {
        let ranges = comments ? [] : permissionIDs
        var open: Set<String> = []
        var free = protection?.mode == .forms && pageSetup.formProtected == false
        var sections: [UUID: Bool] = [:]
        if protection?.mode == .forms {
            for block in body.reversed() {
                if case .paragraph(let paragraph) = block, let setup = paragraph.section { free = setup.formProtected == false }
                for paragraph in block.paragraphs { sections[paragraph.id] = free }
            }
        }
        func filter(_ blocks: [Block]) -> [Block] {
            blocks.map { block in
                switch block {
                case .paragraph(var paragraph):
                    paragraph.originalXML = nil
                    paragraph.originalInlines = nil
                    if comments {
                        paragraph.inlines = InlineNormalizer.normalized(paragraph.inlines.filter { CommentAnchors.marker($0) == nil })
                        return .paragraph(paragraph)
                    }
                    paragraph.inlines = paragraph.inlines.filter { inline in
                        if case .paragraphChild(let xml, _) = inline.content, xml.contains("perm") {
                            if let marker = Self.permission(xml), ranges.contains(marker.id) {
                                if marker.boundary == .start { open.insert(marker.id) } else { open.remove(marker.id) }
                            }
                            return true
                        }
                        return open.isEmpty && sections[paragraph.id] != true
                    }
                    return .paragraph(paragraph)
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            table.rows[row].cells[cell].blocks = filter(table.rows[row].cells[cell].blocks)
                        }
                    }
                    return .table(table)
                case .preserved: return block
                }
            }
        }
        return filter(body)
    }
}
