import Foundation

/// Reads a `.docx` (or `.docm`) package into a `WordDocument`.
public enum DOCXReader: Sendable {
    public static func document(from data: Data) throws -> WordDocument {
        try document(fromParts: ZipArchive.entries(in: data))
    }

    private static func applyPageHints(_ elements: [XMLElement], count: Int, blocks: inout [Block]) {
        var breaks = 0
        var paragraph = 0
        var hints: [Int: Int] = [:]
        for element in elements {
            let before = breaks
            var stack = [element]
            while let node = stack.popLast() {
                if node.name == "lastRenderedPageBreak" { breaks += 1 }
                stack.append(contentsOf: node.children)
            }
            guard element.name == "p" else { continue }
            defer { paragraph += 1 }
            guard breaks == before + 1, paragraph > 0,
                  let first = element.children.first(where: {
                      !["pPr", "bookmarkStart", "bookmarkEnd", "proofErr", "commentRangeStart"].contains($0.name)
                  }), first.name == "r",
                  first.children.first(where: { $0.name != "rPr" })?.name == "lastRenderedPageBreak"
            else { continue }
            hints[paragraph] = breaks
        }
        guard breaks == count - 1, !hints.isEmpty else { return }
        var index = 0
        for i in blocks.indices {
            guard case .paragraph(var p) = blocks[i] else { continue }
            defer { index += 1 }
            guard let page = hints[index], !p.plainText.isEmpty,
                  !p.inlines.contains(where: { $0.content == .pageBreak || $0.content == .columnBreak }) else { continue }
            p.savedPageIndex = page
            blocks[i] = .paragraph(p)
        }
    }

    public static func document(fromParts parts: [String: Data]) throws -> WordDocument {
        let packageRelationships = relationships(at: "_rels/.rels", in: parts)
        let documentPath = packageRelationships.values
            .first { $0.type == OOXML.officeDocumentType || $0.type.hasSuffix("/officeDocument") }
            .map { DOCXPaths.resolve($0.target, relativeTo: "") } ?? "word/document.xml"
        guard let documentData = parts[documentPath] else { throw DOCXError.missingMainDocument }

        let relationships = relationships(at: DOCXPaths.relationshipsPath(for: documentPath), in: parts)
        func part(ofType type: String) -> Data? {
            relationships.values.first { $0.type == type && !$0.isExternal }
                .flatMap { parts[DOCXPaths.resolve($0.target, relativeTo: documentPath)] }
        }

        let root = try XMLLite.parse(documentData)
        let bodies = root.children(named: "body")
        guard !bodies.isEmpty else { throw DOCXError.missingBody }
        let linePitch = (bodies.last?.children.last).flatMap { $0.name == "sectPr" ? PageSetupReader.pageSetup(from: $0).linePitch : nil }

        let settings = part(ofType: OOXML.settingsType).flatMap { try? XMLLite.parse($0) }
        let theme = part(ofType: OOXML.themeType).flatMap { try? XMLLite.parse($0) }
        let colors = WordColors.palette(theme, mapping: settings?.firstChild(named: "clrSchemeMapping"))
        var styles = part(ofType: OOXML.stylesType).flatMap { try? XMLLite.parse($0) }
            .map { StyleReader.styleSheet(from: $0, linePitch: linePitch, colors: colors) } ?? StyleSheet()
        if let data = part(ofType: OOXML.fontTableType), let table = try? XMLLite.parse(data) {
            for font in table.children(named: "font") {
                guard let name = font.attribute("name"), !name.isEmpty else { continue }
                styles.fonts[name] = StyleSheet.FontInfo(
                    alternate: font.firstChild(named: "altName")?.attribute("val"),
                    family: font.firstChild(named: "family")?.attribute("val"),
                    fixedPitch: font.firstChild(named: "pitch")?.attribute("val") == "fixed"
                )
            }
        }
        styles.themeColors = colors
        if let math = settings?.firstChild(named: "mathPr") { styles.mathDefaults = .init(math) }
        styles.fixedAutomaticSpacing = PropertyReader.isOn(settings?.firstDescendant(atPath: "compat/doNotUseHTMLParagraphAutoSpacing")) == true
        styles.autoHyphenation = PropertyReader.isOn(settings?.firstChild(named: "autoHyphenation")) == true
        styles.doNotHyphenateCaps = PropertyReader.isOn(settings?.firstChild(named: "doNotHyphenateCaps")) == true
        styles.hyphenationZone = settings?.firstChild(named: "hyphenationZone")?.attribute("val").flatMap(UInt16.init).map(Int.init)
        styles.consecutiveHyphenLimit = settings?.firstChild(named: "consecutiveHyphenLimit")?.attribute("val").flatMap(UInt16.init).map(Int.init)
        if let theme {
            StyleReader.readThemeFonts(theme, language: settings?.firstChild(named: "themeFontLang"), into: &styles)
        }
        var numbering = NumberingDefinitions()
        if let relation = relationships.values.first(where: { $0.type == OOXML.numberingType && !$0.isExternal }) {
            let path = DOCXPaths.resolve(relation.target, relativeTo: documentPath)
            if let bytes = parts[path], let definitions = try? XMLLite.parse(bytes) {
                numbering = StyleReader.numbering(from: definitions, colors: colors)
                let links = Self.relationships(at: DOCXPaths.relationshipsPath(for: path), in: parts)
                let reader = ReadContext(namespaces: definitions.namespaceDeclarations, relationships: links, styles: styles,
                                         drawings: .init(parts: parts, relationships: links, documentPath: path))
                for bullet in definitions.children(named: "numPicBullet") {
                    guard let id = bullet.attribute("numPicBulletId").flatMap(Int.init),
                          let image = reader.pictureBullet(bullet) else { continue }
                    numbering.picturePart = path
                    numbering.pictures[id] = image
                }
            }
        }

        let context = ReadContext(
            namespaces: root.namespaceDeclarations, relationships: relationships, styles: styles,
            drawings: DrawingObjectReader.Package(parts: parts, relationships: relationships, documentPath: documentPath)
        )
        context.textBoxChains = DrawingObjectReader.textBoxColumns(in: root)
        context.gutterAtTop = PropertyReader.isOn(settings?.firstChild(named: "gutterAtTop")) == true
        context.mirrorMargins = PropertyReader.isOn(settings?.firstChild(named: "mirrorMargins")) == true
        context.linePitch = linePitch
        // Some writers split the body in two. Rather than lose what the
        // later ones hold, Libretto reads them as one, ending with the last
        // one's section; it writes back the single body the format allows.
        var children = bodies.flatMap(\.children)
        let finalSection = children.last?.name == "sectPr" ? children.removeLast() : nil
        context.pageLeft = max(0, finalSection.map { PageSetupReader.pageSetup(from: $0, colors: colors) }?.marginLeft ?? 1440)
        var (blocks, trailing) = context.blocks(from: children)

        var pageSetup = finalSection.map { PageSetupReader.pageSetup(from: $0, colors: colors) } ?? PageSetup()
        pageSetup.gutterAtTop = context.gutterAtTop
        pageSetup.mirrorMargins = context.mirrorMargins
        pageSetup.preservedXML = finalSection.flatMap { context.serialize($0) }
        pageSetup.original = pageSetup.values

        // The body ends with a paragraph, which Word adds after a closing
        // table or content control, and the editor needs as well.
        if case .paragraph = blocks.last {} else { blocks.append(.paragraph(Paragraph())) }

        var report = context.report
        let protection = DocumentProtection(settings)
        if protection != nil { report.insert(.editingRestrictions) }
        if parts.keys.contains(where: { $0.lowercased().hasSuffix("vbaproject.bin") }) { report.insert(.macros) }


        // Another part's content, read as the body's is, by that part's own relationships.
        func reader(forPartAt path: String, root: XMLElement) -> ReadContext {
            let relationships = Self.relationships(at: DOCXPaths.relationshipsPath(for: path), in: parts)
            let context = ReadContext(
                namespaces: root.namespaceDeclarations, relationships: relationships, styles: styles,
                drawings: DrawingObjectReader.Package(parts: parts, relationships: relationships, documentPath: path)
            )
            context.linePitch = linePitch
            return context
        }
        // Every header and footer a section refers to, by relationship, the last section's and the others'.
        var headerFooters: [String: HeaderFooterText] = [:]
        let sections = [pageSetup] + blocks.compactMap { block -> PageSetup? in
            if case .paragraph(let paragraph) = block { return paragraph.section } else { return nil }
        }
        let references = sections.flatMap { section in
            section.headerFooters.headers.values.map { ($0, false) } + section.headerFooters.footers.values.map { ($0, true) }
        }
        for (id, isFooter) in references where headerFooters[id] == nil {
            guard let relationship = relationships[id], !relationship.isExternal else { continue }
            let path = DOCXPaths.resolve(relationship.target, relativeTo: documentPath)
            guard let xml = parts[path].flatMap({ try? XMLLite.parse($0) }) else { continue }
            var text = HeaderFooterReader.text(from: xml)
            text.isFooter = isFooter
            text.blocks = reader(forPartAt: path, root: xml).blocks(from: xml.children).blocks
            text.partPath = path
            text.watermark = HeaderFooterReader.watermark(in: xml)
            headerFooters[id] = text
        }
        let evenAndOdd = PropertyReader.isOn(settings?.firstChild(named: "evenAndOddHeaders")) ?? false
        let tracksRevisions = PropertyReader.isOn(settings?.firstChild(named: "trackRevisions")) ?? false

        var document = WordDocument(
            body: blocks, pageSetup: pageSetup, styles: styles, numbering: numbering,
            headerFooters: headerFooters,
            package: DocumentPackage(
                parts: parts, documentPath: documentPath, relationships: relationships,
                rootAttributesXML: root.qualifiedAttributes.sorted { $0.key < $1.key }
                    .map { " \($0.key)=\"\(XMLLite.escape($0.value))\"" }.joined(),
                namespaces: root.namespaceDeclarations
            ),
            unsupportedFeatures: report
        )
        let aliases = ["creator": "AUTHOR", "description": "COMMENTS", "lastModifiedBy": "LASTSAVEDBY", "revision": "REVNUM"]
        for (kind, fallback) in [("core-properties", "core"), ("extended-properties", "app"), ("custom-properties", "custom")] {
            let relationship = packageRelationships.values.first { $0.type.hasSuffix("/" + kind) && !$0.isExternal }
            let path = relationship.map { DOCXPaths.resolve($0.target, relativeTo: "") } ?? "docProps/\(fallback).xml"
            guard let data = parts[path], let root = try? XMLLite.parse(data) else { continue }
            if kind == "extended-properties", let pages = root.firstChild(named: "Pages")?.text,
               let count = Int(pages), count > 1 {
                applyPageHints(children, count: count, blocks: &document.body)
            }
            for (index, node) in root.children.enumerated() {
                if kind == "custom-properties" {
                    guard node.name == "property", let name = node.attribute("name"), node.children.count == 1, let value = node.children.first, value.children.isEmpty else { continue }
                    let key = name.uppercased()
                    let suppliesField = document.fieldProperties[key] == nil && !WordDocument.standardPropertyKeys.contains(key)
                    let property = CustomProperty(name: name, type: value.name, index: index, suppliesField: suppliesField, value: value.text)
                    document.customProperties.append(property)
                    if suppliesField { document.fieldProperties[key] = value.text }
                } else if node.children.isEmpty {
                    document.fieldProperties[aliases[node.name] ?? node.name.uppercased()] = node.text
                }
            }
        }
        document.package.embeddedPreviews = context.embeddedPreviews
        if !context.embeddedIDs.isEmpty {
            document.package.embeddedFields = EmbeddedOffice.fields(in: document.package, ids: context.embeddedIDs)
        }
        document.trailingXML = trailing
        document.protection = protection
        document.trackRevisions = tracksRevisions || protection?.mode == .trackedChanges
        document.originalTrackRevisions = tracksRevisions
        document.evenAndOddHeaders = evenAndOdd
        document.originalEvenAndOddHeaders = evenAndOdd
        for kind in NoteKind.allCases {
            guard let path = document.package.path(ofPartOfType: OOXML.notesType(kind)),
                  let root = parts[path].flatMap({ try? XMLLite.parse($0) }) else { continue }
            let context = reader(forPartAt: path, root: root)
            for element in root.children(named: kind.rawValue) {
                guard let type = element.attribute("type"), type == "separator" || type == "continuationSeparator" else { continue }
                let paragraphs = element.children(named: "p")
                let rule = paragraphs.contains { $0.children(named: "r").contains { $0.firstChild(named: type) != nil } }
                document.noteSeparators.append(.init(kind: kind, continuation: type == "continuationSeparator",
                                                     rule: rule, paragraphs: paragraphs.map(context.paragraph(from:))))
            }
            document.notes += NoteReader.notes(from: root, kind: kind, paragraph: context.paragraph(from:))
        }
        document.originalNotes = document.notes
        document.noteSettings = PropertyReader.noteSettings(settings)
        if let interval = settings?.firstChild(named: "defaultTabStop")?.attribute("val").flatMap(Int.init), interval > 0 {
            document.defaultTabStop = interval
        }
        if let format = settings?.firstDescendant(atPath: "footnotePr/numFmt")?.attribute("val") {
            document.footnoteFormat = format
        }
        if let format = settings?.firstDescendant(atPath: "endnotePr/numFmt")?.attribute("val") {
            document.endnoteFormat = format
        }
        if let path = document.package.path(ofPartOfType: OOXML.commentsType),
           let comments = parts[path].flatMap({ try? XMLLite.parse($0) }) {
            let extended = part(ofType: OOXML.commentsExtendedType).flatMap { try? XMLLite.parse($0) }
            let context = reader(forPartAt: path, root: comments)
            document.comments = CommentReader.comments(from: comments, extended: extended, paragraph: context.paragraph(from:))
            document.originalComments = document.comments
        }
        return document
    }

    public static func relationships(at path: String, in parts: [String: Data]) -> [String: DocumentPackage.Relationship] {
        guard let data = parts[path], let root = try? XMLLite.parse(data) else { return [:] }
        var result: [String: DocumentPackage.Relationship] = [:]
        for element in root.children(named: "Relationship") {
            guard let id = element.attribute("Id"), let target = element.attribute("Target") else { continue }
            result[id] = DocumentPackage.Relationship(
                type: element.attribute("Type") ?? "", target: target,
                isExternal: element.attribute("TargetMode") == "External"
            )
        }
        return result
    }
}

// MARK: - Body

/// What reading the body needs to hand around, and what it learns on the way.
private final class ReadContext {
    let namespaces: [String: String]
    let relationships: [String: DocumentPackage.Relationship]
    let styles: StyleSheet
    /// What charts and diagrams are read from.
    var embeddedIDs: [String] = []
    var embeddedPreviews: [String: Data] = [:]
    let drawings: DrawingObjectReader.Package
    private var colors: [String: String] { styles.themeColors }
    /// The document's linked text boxes, by the `id` they share.
    var textBoxChains: [String: (content: XMLElement?, areas: [Int: [ShapeFrame]])] = [:]
    /// The document grid's line pitch, which spacing measured in lines counts in.
    var pageLeft = 0
    var gutterAtTop = false
    var mirrorMargins = false
    var linePitch: Int?
    var report = UnsupportedFeatureReport()

    init(
        namespaces: [String: String], relationships: [String: DocumentPackage.Relationship], styles: StyleSheet,
        drawings: DrawingObjectReader.Package
    ) {
        self.namespaces = namespaces
        self.relationships = relationships
        self.styles = styles
        self.drawings = drawings
    }

    func serialize(_ element: XMLElement) -> String? {
        XMLLite.serialize(element, inheritedNamespaces: namespaces)
    }

    /// Reads body-level (or cell-level) content. Elements that are not blocks
    /// in their own right, such as bookmarks between paragraphs, ride along
    /// with the block after them; any left at the end are returned separately.
    func blocks(from elements: [XMLElement]) -> (blocks: [Block], trailing: [String]) {
        var blocks: [Block] = []
        var pending: [String] = []
        for element in elements {
            switch element.name {
            case "p":
                var paragraph = paragraph(from: element)
                paragraph.leadingXML = pending
                pending = []
                blocks.append(.paragraph(paragraph))
            case "tbl" where Self.isEditableTable(element):
                var table = table(from: element)
                table.leadingXML = pending
                pending = []
                blocks.append(.table(table))
            case "tbl":
                // Rows inside content controls, tracked row changes and the
                // like: kept whole and shown, rather than rebuilt without them.
                guard let xml = serialize(element) else { continue }
                let text = element.children.filter { $0.name != "tblPr" && $0.name != "tblGrid" }
                    .map { HeaderFooterReader.plainText(of: $0) }.filter { !$0.isEmpty }.joined(separator: "\n")
                blocks.append(.preserved(PreservedBlock(
                    xml: xml, displayText: text, kind: .other, leadingXML: pending, content: [.table(table(from: element))]
                )))
                pending = []
            case "sdt":
                report.insert(.contentControls)
                guard let xml = serialize(element) else { continue }
                let text = element.firstChild(named: "sdtContent").map { content in
                    content.children.map { HeaderFooterReader.plainText(of: $0) }
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                } ?? ""
                let content = element.firstChild(named: "sdtContent").map { self.blocks(from: Self.unwrapped($0.children)).blocks }
                blocks.append(.preserved(PreservedBlock(
                    xml: xml, displayText: text, kind: .contentControl, leadingXML: pending, content: content ?? []
                )))
                pending = []
            case "sectPr":
                continue
            default:
                if let xml = serialize(element) { pending.append(xml) }
            }
        }
        return (blocks, pending)
    }

    // MARK: Paragraphs

    func paragraph(from element: XMLElement) -> Paragraph {
        var paragraph = Paragraph()
        paragraph.attributesXML = element.qualifiedAttributes.sorted { $0.key < $1.key }
            .map { " \($0.key)=\"\(XMLLite.escape($0.value))\"" }.joined()
        if let pPr = element.firstChild(named: "pPr") {
            paragraph.properties = PropertyReader.paragraphProperties(from: pPr, colors: colors)
            PropertyReader.applyCharacterUnits(
                from: pPr, to: &paragraph.properties,
                fontSize: styles.resolvedRunStyle(
                    RunStyle(), paragraphStyleID: paragraph.properties.styleID ?? styles.defaultParagraphStyleID
                ).fontSize ?? 22,
                linePitch: linePitch
            )
            paragraph.originalProperties = paragraph.properties
            paragraph.preservedPropertiesXML = serialize(pPr)
            if let sectPr = pPr.firstChild(named: "sectPr") {
                var section = PageSetupReader.pageSetup(from: sectPr, colors: colors)
                section.gutterAtTop = gutterAtTop
                section.mirrorMargins = mirrorMargins
                section.preservedXML = serialize(sectPr)
                section.original = section.values
                paragraph.section = section
            }
            if let mark = pPr.firstChild(named: "rPr")?.children
                .first(where: { Revision.Kind(rawValue: $0.name) != nil }) {
                paragraph.markRevision = revision(from: mark)
                paragraph.originalMarkRevision = paragraph.markRevision
            }
        }

        var inlines = inlineChildren(of: element, hyperlink: nil, revision: nil)
        if inlines.contains(where: { if case .runChild(let xml, _) = $0.content { return xml.contains("ffData") }; return false }) {
            for field in Fields.fields(in: inlines) {
                guard case .runChild(let xml, _) = inlines[field.begin].content,
                      let form = XMLLite.fragment(xml, namespaces: DOCXPatcher.namespaceBindings(for: xml))?.firstChild(named: "ffData")
                else { continue }
                report.insert(.legacyForms)
                let start = (field.separator ?? field.end - 1) + 1
                guard inlines[start..<field.end].allSatisfy({ $0.plainText.isEmpty }) else { continue }
                let value: String?
                if let box = form.firstChild(named: "checkBox") {
                    value = PropertyReader.isOn(box.firstChild(named: "checked") ?? box.firstChild(named: "default")) == true ? "☒" : "☐"
                } else if let list = form.firstChild(named: "ddList") {
                    let index = (list.firstChild(named: "result") ?? list.firstChild(named: "default"))?.attribute("val").flatMap(Int.init) ?? 0
                    let entries = list.children(named: "listEntry")
                    value = entries.indices.contains(index) ? entries[index].attribute("val") : nil
                } else {
                    value = form.firstDescendant(atPath: "textInput/default")?.attribute("val")
                }
                if let value { inlines[field.begin].content = .runChild(xml: xml, display: value) }
            }
        }
        for field in Fields.fields(in: inlines) {
            Fields.hideInstructionResults(&inlines, field: field)
            guard let separator = field.separator, let link = Fields.hyperlink(field.code) else { continue }
            for index in (separator + 1)..<field.end where inlines[index].hyperlink == nil {
                inlines[index].hyperlink = link
            }
        }
        paragraph.inlines = InlineNormalizer.normalized(inlines)
        paragraph.originalInlines = paragraph.inlines
        paragraph.originalXML = serialize(element)
        return paragraph
    }

    private func inlineChildren(of element: XMLElement, hyperlink: Hyperlink?, revision: Revision?) -> [Inline] {
        func enabled(_ layout: XMLElement, _ name: String) -> Bool {
            ["1", "on", "true"].contains(layout.attribute(name) ?? "")
        }
        func typography(_ child: XMLElement) -> XMLElement? {
            guard child.name == "r", let layout = child.firstChild(named: "rPr")?.firstChild(named: "eastAsianLayout"),
                  enabled(layout, "combine") || enabled(layout, "vert"),
                  child.children.allSatisfy({ $0.name == "rPr" || $0.name == "t" }) else { return nil }
            return layout
        }
        var result: [Inline] = []
        var index = 0
        let children = element.children
        while index < children.count {
            let first = children[index]
            if let layout = typography(first) {
                let combined = enabled(layout, "combine")
                let id = layout.attribute("id")
                var end = index
                var pieces: [DisplayRun] = []
                var xml = ""
                repeat {
                    let child = children[end]
                    guard let source = serialize(child) else { break }
                    let style = child.firstChild(named: "rPr").map(runFormat) ?? RunFormat()
                    let text = HeaderFooterReader.plainText(of: child)
                    if !text.isEmpty { pieces.append(DisplayRun(text: text, format: style)) }
                    xml += source
                    end += 1
                    guard let id, end < children.count, let next = typography(children[end]),
                          next.attribute("id") == id, enabled(next, "combine") == combined else { break }
                } while true
                let display = pieces.map(\.text).joined()
                if let format = pieces.first?.format, !combined || display.count > 1 {
                    var inline = Inline(.paragraphChild(xml: xml, display: display), format: format,
                                        hyperlink: hyperlink, revision: revision, displayRuns: pieces)
                    if combined {
                        let brackets = ["round": "()", "square": "[]", "angle": "〈〉", "curly": "{}"]
                        inline.combinedBrackets = brackets[layout.attribute("combineBrackets") ?? ""] ?? ""
                    } else {
                        inline.rotatedCompression = enabled(layout, "vertCompress")
                    }
                    result.append(inline)
                    index = end
                    continue
                }
                if end > index {
                    for child in children[index..<end] { result += run(from: child, hyperlink: hyperlink, revision: revision) }
                    index = end
                    continue
                }
            }
            result += inlines(from: first, hyperlink: hyperlink, revision: revision)
            index += 1
        }
        return result
    }

    fileprivate func inlines(from child: XMLElement, hyperlink: Hyperlink?, revision: Revision?) -> [Inline] {
        switch child.name {
        case "pPr":
            return []
        case "r":
            return run(from: child, hyperlink: hyperlink, revision: revision)
        case "hyperlink" where hyperlink == nil:
            let link = self.hyperlink(from: child)
            return inlineChildren(of: child, hyperlink: link, revision: revision)
        case "bookmarkStart", "bookmarkEnd", "proofErr", "permStart", "permEnd",
             "moveFromRangeStart", "moveFromRangeEnd", "moveToRangeStart", "moveToRangeEnd",
             "commentRangeStart", "commentRangeEnd":
            return marker(child, hyperlink: hyperlink, revision: revision)
        case "ins" where revision == nil, "moveTo" where revision == nil,
             "del" where revision == nil, "moveFrom" where revision == nil:
            // A tracked change's runs are content like any other, marked as the change.
            let change = self.revision(from: child)
            return inlineChildren(of: child, hyperlink: hyperlink, revision: change)
        case "oMath", "oMathPara":
            // Kept whole, and drawn; its text is what the reader and plain text show.
            return token(child, display: HeaderFooterReader.plainText(of: child), hyperlink: hyperlink, revision: revision)
        case "fldSimple":
            let link = hyperlink ?? child.attribute("instr").flatMap(Fields.hyperlink)
            return token(child, display: HeaderFooterReader.plainText(of: child), hyperlink: link, revision: revision, drawsRuns: true)
        case "sdt":
            report.insert(.contentControls)
            if let picture = formPicture(child) {
                var result = token(child, display: "\u{FFFC}", hyperlink: hyperlink, revision: revision)
                if !result.isEmpty { result[0].displayImage = picture }
                return result
            }
            var display = HeaderFooterReader.plainText(of: child)
            if display.isEmpty, let box = child.firstDescendant(atPath: "sdtPr/checkbox") {
                let checked = PropertyReader.isOn(box.firstChild(named: "checked")) == true
                let state = box.firstChild(named: checked ? "checkedState" : "uncheckedState")
                let symbol = state?.attribute("val").flatMap { UInt32($0, radix: 16) }.flatMap(UnicodeScalar.init)
                display = symbol.map(String.init) ?? (checked ? "☒" : "☐")
            }
            return token(child, display: display, hyperlink: hyperlink, revision: revision, drawsRuns: true)
        default:
            // fldSimple, smartTag, customXml and the like: kept whole, shown as their text, each run in its formatting.
            return token(
                child, display: HeaderFooterReader.plainText(of: child), hyperlink: hyperlink, revision: revision,
                drawsRuns: true
            )
        }
    }

    private func revision(from element: XMLElement) -> Revision {
        Revision(
            kind: Revision.Kind(rawValue: element.name) ?? .insertion, author: element.attribute("author"),
            date: element.attribute("date"),
            attributesXML: element.qualifiedAttributes.filter { !$0.key.hasPrefix("xmlns") }
                .sorted { $0.key < $1.key }
                .map { " \($0.key)=\"\(XMLLite.escape($0.value))\"" }.joined()
        )
    }

    private func marker(_ element: XMLElement, hyperlink: Hyperlink?, revision: Revision?) -> [Inline] {
        guard let xml = serialize(element) else { return [] }
        return [Inline(.paragraphChild(xml: xml, display: nil), hyperlink: hyperlink, revision: revision)]
    }

    private func token(
        _ element: XMLElement, display: String?, hyperlink: Hyperlink?, revision: Revision?, drawsRuns: Bool = false
    ) -> [Inline] {
        guard let xml = serialize(element) else { return [] }
        let firstRun = firstDescendant(named: "r", in: element)
        let format = firstRun.flatMap { $0.firstChild(named: "rPr") }.map(runFormat) ?? RunFormat()
        // Shown within its paragraph, so its own line breaks must not end it.
        let shown = display.flatMap { $0.isEmpty ? nil : $0.replacingOccurrences(of: "\n", with: "\u{2028}") }
        var inline = Inline(.paragraphChild(xml: xml, display: shown), format: format, hyperlink: hyperlink, revision: revision)
        if drawsRuns, let shown {
            let runs = displayRuns(of: element, outside: format)
            // Only when they read as the element does, and do not all look alike.
            if runs.map(\.text).joined() == shown, runs.contains(where: { $0.format != format }) {
                inline.displayRuns = runs
            }
        }
        return [inline]
    }

    /// An element's text as `HeaderFooterReader.plainText` reads it, split where
    /// the formatting of the runs it is in changes. Text outside any run looks like `outside`.
    private func displayRuns(of element: XMLElement, outside: RunFormat) -> [DisplayRun] {
        var runs: [DisplayRun] = []
        var text = ""
        func add(_ string: String, _ format: RunFormat) {
            guard !string.isEmpty else { return }
            text += string
            let string = string.replacingOccurrences(of: "\n", with: "\u{2028}")
            if let last = runs.last, last.format == format {
                runs[runs.count - 1].text += string
            } else {
                runs.append(DisplayRun(text: string, format: format))
            }
        }
        func visit(_ node: XMLElement, _ format: RunFormat) {
            switch node.name {
            case "t": add(node.text, format)
            case "delText": return
            case "tab": add("\t", format)
            case "br", "cr": add("\n", format)
            case "instrText", "rPr", "pPr", "rt": return
            case "r":
                let own = node.firstChild(named: "rPr").map(runFormat) ?? RunFormat()
                node.children.forEach { visit($0, own) }
            case "p" where !text.isEmpty: add("\n", format); node.children.forEach { visit($0, format) }
            default: node.children.forEach { visit($0, format) }
            }
        }
        visit(element, outside)
        return runs
    }

    private func hyperlink(from element: XMLElement) -> Hyperlink {
        let id = element.attribute("id")
        let url = id.flatMap { relationships[$0] }.flatMap { $0.isExternal ? URL(string: $0.target) : nil }
        return Hyperlink(
            relationshipID: id, anchor: element.attribute("anchor"), url: url,
            attributesXML: element.qualifiedAttributes.sorted { $0.key < $1.key }
                .map { " \($0.key)=\"\(XMLLite.escape($0.value))\"" }.joined()
        )
    }

    private func runFormat(_ rPr: XMLElement) -> RunFormat {
        let style = PropertyReader.runStyle(from: rPr, colors: colors)
        return RunFormat(style: style, original: style, preservedPropertiesXML: serialize(rPr))
    }

    private func run(from element: XMLElement, hyperlink: Hyperlink?, revision: Revision?) -> [Inline] {
        let format = element.firstChild(named: "rPr").map(runFormat) ?? RunFormat()
        return runChildren(of: element, format: format, hyperlink: hyperlink, revision: revision)
    }

    private func runChildren(of element: XMLElement, format: RunFormat, hyperlink: Hyperlink?, revision: Revision?) -> [Inline] {
        var result: [Inline] = []
        func add(_ content: InlineContent) {
            result.append(Inline(content, format: format, hyperlink: hyperlink, revision: revision))
        }
        func keep(_ child: XMLElement, display: String?) {
            guard let xml = serialize(child) else { return }
            add(.runChild(xml: xml, display: display))
        }

        var consumedMark = false
        for (index, child) in element.children.enumerated() {
            if consumedMark {
                consumedMark = false
                continue
            }
            switch child.name {
            case "rPr", "lastRenderedPageBreak":
                continue
            case "t", "delText":
                if !child.text.isEmpty { add(.text(child.text)) }
            case "tab":
                add(.tab)
            case "br":
                switch child.attribute("type") {
                case "page": add(.pageBreak)
                case "column": add(.columnBreak)
                default: add(.lineBreak)
                }
            case "cr":
                add(.lineBreak)
            case "noBreakHyphen":
                add(.text("\u{2011}"))
            case "softHyphen":
                add(.text("\u{00AD}"))
            case "ruby":
                guard let xml = serialize(child) else { continue }
                let base = child.firstChild(named: "rubyBase")
                let guide = child.firstChild(named: "rt")
                let text = base.map(HeaderFooterReader.plainText) ?? ""
                let reading = guide?.children.map(HeaderFooterReader.plainText).joined() ?? ""
                add(.runChild(xml: xml, display: text.isEmpty ? nil : text))
                if !text.isEmpty && !reading.isEmpty {
                    let properties = child.firstChild(named: "rubyPr")
                    func size(_ name: String) -> Int? {
                        guard let raw = properties?.firstChild(named: name)?.attribute("val"),
                              let value = Int(raw), (1...1638).contains(value) else { return nil }
                        return value
                    }
                    var style = format.style.merged(with: base?.firstDescendant(atPath: "r/rPr").map(runFormat)?.style ?? RunStyle())
                    style.fontSize = size("hpsBaseText") ?? style.fontSize
                    var annotation = guide?.firstDescendant(atPath: "r/rPr").map(runFormat)?.style ?? RunStyle()
                    annotation.fontSize = size("hps") ?? annotation.fontSize ?? max(1, (style.fontSize ?? 22) / 2)
                    result[result.count - 1].ruby = Inline.Ruby(
                        reading: reading, baseStyle: style, readingStyle: annotation,
                        alignment: properties?.firstChild(named: "rubyAlign")?.attribute("val") ?? "center",
                        raise: size("hpsRaise")
                    )
                }
            case "sym":
                let code = child.attribute("char").flatMap { UInt32($0, radix: 16) } ?? 0x25A1
                let scalar = UnicodeScalar(code >= 0xF000 ? code - 0xF000 : code) ?? "\u{25A1}"
                keep(child, display: String(Character(scalar)))
            case "drawing":
                if let image = image(from: child) ?? object(from: child, keeping: child) {
                    add(.image(image))
                } else {
                    report.insert(.shapes)
                    keep(child, display: "\u{25A2}")
                }
            case "AlternateContent":
                // Usually a shape, with an old-style drawing of itself as the fallback. The shape is read,
                // unless Libretto can't draw it as Word does and the fallback is a picture of it, which
                // is drawn instead. Either way the whole is kept to write back.
                let choice = child.children(named: "Choice").first { $0.firstChild(named: "drawing") != nil }
                let drawing = choice?.firstChild(named: "drawing")
                let container = drawing?.children.first { $0.name == "inline" || $0.name == "anchor" }
                if let drawing, let image = image(from: drawing) {
                    var image = image
                    image.xml = serialize(child)
                    add(.image(image))
                } else if let container, DrawingObjectReader.isDrawnSimplified(container, package: drawings),
                          let picture = fallbackPicture(in: child, choice: container) {
                    add(.image(picture))
                } else if let drawing, let object = object(from: drawing, keeping: child) {
                    add(.image(object))
                } else if let picture = fallbackPicture(in: child, choice: container) {
                    add(.image(picture))
                } else {
                    report.insert(.shapes)
                    keep(child, display: "\u{25A2}")
                }
            case "pict", "object":
                // An old-style shape or an embedded object, drawn as the picture it keeps of itself, if any.
                report.insert(child.name == "object" ? .embeddedObjects : .shapes)
                let ole = child.firstChild(named: "OLEObject")
                if let id = ole?.attribute("id"), ole?.attribute("Type") == "Embed" { embeddedIDs.append(id) }
                if var picture = vmlPicture(in: child, sizedLike: nil) ?? embeddedPreview(child, ole: ole) {
                    picture.altText = picture.altText ?? ole?.attribute("ProgID")
                    picture.xml = serialize(child)
                    add(.image(picture))
                } else {
                    keep(child, display: "\u{25A2}")
                }
            case "footnoteReference", "endnoteReference":
                guard let id = child.attribute("id"), let xml = serialize(child) else {
                    keep(child, display: nil)
                    continue
                }
                var reference = NoteReference(kind: child.name == "footnoteReference" ? .footnote : .endnote, id: id, xml: xml)
                if let flag = child.attribute("customMarkFollows"), ["true", "1", "on"].contains(flag) {
                    reference.customMark = "\u{200B}"
                    if index + 1 < element.children.count {
                        let mark = element.children[index + 1]
                        if mark.name == "t", let first = mark.text.first {
                            reference.customMark = String(first)
                            reference.xml += "<w:t>\(XMLLite.escape(String(first)))</w:t>"
                            consumedMark = true
                            add(.note(reference))
                            if mark.text.count > 1 { add(.text(String(mark.text.dropFirst()))) }
                            continue
                        }
                        if mark.name == "sym", let code = mark.attribute("char").flatMap({ UInt32($0, radix: 16) }),
                           let scalar = UnicodeScalar(code >= 0xF000 ? code - 0xF000 : code), let symbol = serialize(mark) {
                            reference.customMark = String(scalar)
                            reference.xml += symbol
                            consumedMark = true
                        }
                    }
                }
                add(.note(reference))
            case "commentReference":
                keep(child, display: nil)
            default:
                // Field characters, field codes and other things that take no room.
                keep(child, display: nil)
            }
        }
        return result
    }

    func formPicture(_ control: XMLElement) -> InlineImage? {
        guard control.firstDescendant(atPath: "sdtPr/picture") != nil,
              let content = control.firstChild(named: "sdtContent"),
              let drawing = firstDescendant(named: "drawing", in: content) else { return nil }
        return image(from: drawing)
    }

    private func image(from drawing: XMLElement) -> InlineImage? {
        guard let container = drawing.children.first(where: { $0.name == "inline" || $0.name == "anchor" }),
              firstDescendant(named: "txbx", in: container) == nil,
              firstDescendant(named: "wgp", in: container) == nil,
              let blip = firstDescendant(named: "blip", in: container) else { return nil }
        let vector = firstDescendant(named: "svgBlip", in: blip)?.attribute("embed").flatMap { id -> String? in
            guard let data = drawings.part(data: id), data.count <= 16 * 1024 * 1024,
                  let root = try? XMLLite.parse(data), root.name == "svg", !root.children.isEmpty else { return nil }
            return id
        }
        guard let id = blip.attribute("embed") ?? blip.attribute("link") ?? vector else { return nil }
        let extent = container.firstChild(named: "extent")
        let width = Double(extent?.attribute("cx") ?? "") ?? 0
        let height = Double(extent?.attribute("cy") ?? "") ?? 0
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        var image = InlineImage(
            relationshipID: id, width: width / 12_700, height: height / 12_700,
            xml: serialize(drawing), isFloating: container.name == "anchor"
        )
        image.svgRelationshipID = vector
        image.colorMatrix = DrawingReader.pictureMatrix(blip)
        if let pic = firstDescendant(named: "pic", in: container), let properties = pic.firstChild(named: "spPr") {
            var style = ShapeSpec(fillHex: nil, lineHex: nil)
            DrawingObjectReader.read(properties: properties, style: pic.firstChild(named: "style"), into: &style)
            if !style.lineWidth.isFinite || style.lineWidth <= 0 { style.lineHex = nil }
            if let shadow = style.shadow, !shadow.blur.isFinite || !shadow.distance.isFinite || !shadow.direction.isFinite
                || !(0...512).contains(shadow.blur) || abs(shadow.distance) > 2048 { style.shadow = nil }
            if style.lineHex != nil || style.shadow != nil || style.outline != nil || style.geometry != "rect" {
                image.pictureStyle = style
            }
            if let radius = properties.firstDescendant(atPath: "effectLst/softEdge")?.attribute("rad").flatMap(UInt32.init) {
                image.softEdge = min(Double(radius) / 12_700, min(image.width, image.height) / 2)
            }
        }
        if let source = firstDescendant(named: "srcRect", in: container) {
            func fraction(_ name: String) -> Double { (Double(source.attribute(name) ?? "") ?? 0) / 100_000 }
            image.crop = ImageCrop(left: fraction("l"), top: fraction("t"), right: fraction("r"), bottom: fraction("b"))
        }
        if let transform = firstDescendant(named: "xfrm", in: container) {
            if let rotation = transform.attribute("rot").flatMap(Int32.init) { image.rotation = Double(rotation) / 60_000 }
            image.flipsHorizontally = ["1", "true"].contains(transform.attribute("flipH") ?? "")
            image.flipsVertically = ["1", "true"].contains(transform.attribute("flipV") ?? "")
        }
        readDrawingProperties(container, into: &image)
        if container.name == "anchor" { DrawingReader.readPlacement(of: container, into: &image) }
        return image
    }

    private func readDrawingProperties(_ container: XMLElement, into image: inout InlineImage) {
        guard let properties = container.firstChild(named: "docPr") else { return }
        image.clickRelationshipID = properties.firstChild(named: "hlinkClick")?.attribute("id") ?? image.clickRelationshipID
        image.altText = ["descr", "title"].compactMap { properties.attribute($0) }.first { !$0.trimmed.isEmpty } ?? image.altText
        if let flag = firstDescendant(named: "decorative", in: properties) {
            image.isDecorative = ["1", "true", "on"].contains(flag.attribute("val") ?? "")
        }
    }

    /// A drawing that is not a picture, as an object to draw: a shape, a chart, a diagram.
    private func object(from drawing: XMLElement, keeping kept: XMLElement) -> InlineImage? {
        guard let container = drawing.children.first(where: { $0.name == "inline" || $0.name == "anchor" }),
              let object = DrawingObjectReader.object(
                  in: container, package: drawings,
                  text: DrawingObjectReader.TextReader(paragraphs: shapeText, linked: linkedText)
              ) else { return nil }
        let extent = container.firstChild(named: "extent")
        let width = Double(extent?.attribute("cx") ?? "") ?? 0
        let height = Double(extent?.attribute("cy") ?? "") ?? 0
        guard width > 0, height > 0 else { return nil }
        var image = InlineImage(
            relationshipID: "", width: width / 12_700, height: height / 12_700,
            xml: serialize(kept), isFloating: container.name == "anchor"
        )
        image.object = object
        readDrawingProperties(container, into: &image)
        if container.name == "anchor" { placeFloating(&image, from: container) }
        if DrawingObjectReader.isDrawnSimplified(container, package: drawings) { report.insert(.simplifiedObjects) }
        return image
    }

    /// A text box's paragraphs, in the formatting they and their styles give them.
    private func shapeText(_ content: XMLElement) -> [ShapeParagraph] {
        if content.children.allSatisfy({ $0.name == "p" }) {
            let paragraphs = content.children.map { Block.paragraph(paragraph(from: $0)) }
            return PagesConverter.shapeParagraphs(paragraphs, styles: styles)
        }
        return PagesConverter.shapeParagraphs(blocks(from: content.children).blocks, styles: styles)
    }

    /// The text that runs through the boxes a text box is linked to, and which of them it is.
    private func linkedText(_ wsp: XMLElement) -> (content: XMLElement, flow: LinkedText)? {
        let id: String?
        let place: Int?
        if let box = wsp.firstChild(named: "txbx") {
            (id, place) = (box.attribute("id"), 0)
        } else if let link = wsp.firstChild(named: "linkedTxbx") {
            (id, place) = (link.attribute("id"), link.attribute("seq").flatMap { Int($0) })
        } else {
            return nil
        }
        guard let id, let place, let chain = textBoxChains[id], let content = chain.content, chain.areas.count > 1 else { return nil }
        let order = chain.areas.keys.sorted()
        guard let index = order.firstIndex(of: place) else { return nil }
        let columns = order.compactMap { chain.areas[$0] }
        let start = columns.prefix(index).reduce(0) { $0 + $1.count }
        return (content, LinkedText(areas: columns.flatMap { $0 }, index: start))
    }

    /// The picture an `mc:AlternateContent`'s fallback keeps of the object its choice holds, sized and
    /// placed as that object is, and kept whole to write back.
    private func fallbackPicture(in alternate: XMLElement, choice container: XMLElement?) -> InlineImage? {
        guard let fallback = alternate.firstChild(named: "Fallback") else { return nil }
        var picture: InlineImage?
        if let drawing = fallback.firstChild(named: "drawing"), let image = image(from: drawing),
           isRasterPicture(image.relationshipID) {
            picture = image
        } else if let vml = fallback.children.first(where: { $0.name == "pict" || $0.name == "object" }) {
            picture = vmlPicture(in: vml, sizedLike: container)
        }
        guard var picture else { return nil }
        if let container {
            readDrawingProperties(container, into: &picture)
            let extent = container.firstChild(named: "extent")
            if let width = Double(extent?.attribute("cx") ?? ""), let height = Double(extent?.attribute("cy") ?? ""),
               width > 0, height > 0 {
                picture.width = width / 12_700
                picture.height = height / 12_700
            }
            picture.isFloating = container.name == "anchor"
            picture.wrap = .inline
            if container.name == "anchor" { placeFloating(&picture, from: container) }
        }
        picture.xml = serialize(alternate)
        picture.isStandIn = true
        return picture
    }

    /// The picture a VML shape or embedded object keeps of itself (`v:imagedata`), if it is one every
    /// platform draws, at the size its style gives, or the size of the drawing it stands in for.
    private func vmlPicture(in element: XMLElement, sizedLike container: XMLElement?) -> InlineImage? {
        guard let data = firstDescendant(named: "imagedata", in: element),
              let id = data.attribute("id") ?? data.attribute("relid"), isRasterPicture(id) else { return nil }
        var width = 0.0, height = 0.0
        if let style = data.parent?.attribute("style") {
            for declaration in style.split(separator: ";") {
                let pair = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, let points = Self.points(fromCSS: pair[1]) else { continue }
                if pair[0] == "width" { width = points }
                if pair[0] == "height" { height = points }
            }
        }
        if width <= 0 || height <= 0, let extent = container?.firstChild(named: "extent"),
           let cx = Double(extent.attribute("cx") ?? ""), let cy = Double(extent.attribute("cy") ?? "") {
            width = cx / 12_700
            height = cy / 12_700
        }
        guard width > 0, height > 0 else { return nil }
        var picture = InlineImage(relationshipID: id, width: width, height: height)
        picture.isStandIn = true
        return picture
    }

    private func embeddedPreview(_ element: XMLElement, ole: XMLElement?) -> InlineImage? {
        guard let id = ole?.attribute("id"), let link = relationships[id], !link.isExternal,
              link.type.hasSuffix("/package"), let data = drawings.part(data: id) else { return nil }
        let key = "@preview/" + id
        if embeddedPreviews[key] == nil {
            guard let preview = ZipArchive.officeThumbnail(data) else { return nil }
            embeddedPreviews[key] = preview
        }
        let width = element.attribute("dxaOrig").flatMap(UInt16.init).map(Double.init) ?? 2880
        let height = element.attribute("dyaOrig").flatMap(UInt16.init).map(Double.init) ?? 2160
        var image = InlineImage(relationshipID: key, width: max(1, width / 20), height: max(1, height / 20))
        image.isStandIn = true
        return image
    }

    func pictureBullet(_ element: XMLElement) -> InlineImage? {
        let drawing = firstDescendant(named: "drawing", in: element)
        guard let picture = drawing.flatMap(image(from:)) ?? vmlPicture(in: element, sizedLike: nil),
              picture.width.isFinite, picture.height.isFinite, picture.width > 0, picture.height > 0,
              picture.width <= 512, picture.height <= 512,
              let link = relationships[picture.relationshipID], !link.isExternal, link.type.hasSuffix("/image"),
              isRasterPicture(picture.relationshipID) else { return nil }
        return picture
    }

    /// A VML length (`12pt`, `1.5in`, `2cm`, `20mm`, `96px`) in points.
    static func points(fromCSS value: String) -> Double? {
        let units: [(String, Double)] = [("pt", 1), ("in", 72), ("cm", 72 / 2.54), ("mm", 72 / 25.4), ("px", 0.75), ("pc", 12)]
        for (unit, scale) in units where value.hasSuffix(unit) {
            return Double(value.dropLast(unit.count)).map { $0 * scale }
        }
        return Double(value).map { $0 / 12_700 }
    }

    /// Whether a relationship's part is a picture every platform draws (not EMF or WMF).
    private func isRasterPicture(_ id: String) -> Bool {
        drawings.part(data: id).map(DrawingObjectReader.isRasterPicture) ?? false
    }

    /// Where a floating drawing sits.
    private func placeFloating(_ image: inout InlineImage, from anchor: XMLElement) {
        DrawingReader.readPlacement(of: anchor, into: &image)
    }

    private func firstDescendant(named name: String, in element: XMLElement) -> XMLElement? {
        for child in element.children {
            if child.name == name { return child }
            if let found = firstDescendant(named: name, in: child) { return found }
        }
        return nil
    }

    // MARK: Tables

    /// Whether a table holds only what the table model keeps: rows of cells.
    static func isEditableTable(_ element: XMLElement) -> Bool {
        let rowLevel: Set<String> = ["tblPr", "tblGrid", "tr"]
        let cellLevel: Set<String> = ["tblPrEx", "trPr", "tc"]
        let rows = element.children(named: "tr")
        return !rows.isEmpty
            && element.children.allSatisfy { rowLevel.contains($0.name) }
            && rows.allSatisfy { $0.children.allSatisfy { cellLevel.contains($0.name) } }
    }

    /// Elements as they are shown: those inside custom XML and content
    /// controls in their place, as Word draws them.
    static func unwrapped(_ elements: [XMLElement]) -> [XMLElement] {
        elements.flatMap { element -> [XMLElement] in
            switch element.name {
            case "customXml": return unwrapped(element.children.filter { $0.name != "customXmlPr" })
            case "sdt": return unwrapped(element.firstChild(named: "sdtContent")?.children ?? [])
            default: return [element]
            }
        }
    }

    func table(from element: XMLElement) -> Table {
        let tblPr = element.firstChild(named: "tblPr")
        let styleID = tblPr?.firstChild(named: "tblStyle")?.attribute("val")
        let grid = element.firstChild(named: "tblGrid")?.children(named: "gridCol")
            .map { Int($0.attribute("w") ?? "") ?? 0 } ?? []
        func spacing(_ properties: XMLElement?) -> Int? {
            guard let node = properties?.firstChild(named: "tblCellSpacing") else { return nil }
            if node.attribute("type") == "nil" { return 0 }
            guard (node.attribute("type") ?? "dxa") == "dxa", let value = node.attribute("w").flatMap(Int32.init) else { return nil }
            return min(31680, max(0, Int(value)))
        }
        let explicitBorders = tblPr?.firstChild(named: "tblBorders").map(PropertyReader.hasVisibleBorders)

        // An editable table holds only rows of cells; a kept one, read only to be drawn, may hold
        // them inside content controls.
        let rows = Self.unwrapped(element.children).filter { $0.name == "tr" }.map { row in
            var result = TableRow(
                cells: Self.unwrapped(row.children).filter { $0.name == "tc" }.map(cell),
                exceptionsXML: row.firstChild(named: "tblPrEx").flatMap { serialize($0) },
                preservedPropertiesXML: row.firstChild(named: "trPr").flatMap { serialize($0) },
                isHeader: PropertyReader.isOn(row.firstChild(named: "trPr")?.firstChild(named: "tblHeader")) == true
            )
            result.cannotSplit = PropertyReader.isOn(row.firstChild(named: "trPr")?.firstChild(named: "cantSplit")) == true
            result.cellSpacing = spacing(row.firstChild(named: "trPr")) ?? spacing(row.firstChild(named: "tblPrEx"))
            result.borders = row.firstChild(named: "tblPrEx")?.firstChild(named: "tblBorders").map { PropertyReader.tableBorders($0, colors: colors) }
            if let height = row.firstChild(named: "trPr")?.firstChild(named: "trHeight"),
               let value = height.attribute("val").flatMap({ Int($0) }), value > 0, height.attribute("hRule") != "auto" {
                result.height = value
                result.isHeightExact = height.attribute("hRule") == "exact"
            }
            return result
        }
        var table = Table(
            rows: rows, gridColumns: grid, preservedPropertiesXML: tblPr.flatMap { serialize($0) },
            styleID: styleID,
            hasBorders: explicitBorders ?? styles.tableHasBorders(styleID: styleID)
        )
        table.borderColorHex = tblPr?.firstChild(named: "tblBorders").flatMap { PropertyReader.borderColor($0, colors: colors) }
            ?? styles.tableBorderColor(styleID: styleID)
        table.borders = tblPr?.firstChild(named: "tblBorders").map { PropertyReader.tableBorders($0, colors: colors) }
        table.rightToLeftOverride = PropertyReader.isOn(tblPr?.firstChild(named: "bidiVisual"))
        table.styleRightToLeft = styles.tableRightToLeft(styleID: styleID)
        table.autoFit = tblPr?.firstChild(named: "tblLayout")?.attribute("type") != "fixed"
        (table.preferredWidth, table.preferredFraction) = preferredWidth(tblPr?.firstChild(named: "tblW"))
        table.cellSpacing = spacing(tblPr)
        table.cellMargins = tblPr?.firstChild(named: "tblCellMar").map(PropertyReader.cellMargins)
        table.look = PropertyReader.tableLook(tblPr?.firstChild(named: "tblLook"))
        table.alignment = tblPr?.firstChild(named: "jc")?.attribute("val").flatMap(ParagraphAlignment.init(ooxml:))
            .flatMap { $0 == .center || $0 == .trailing ? $0 : nil }
        if let indent = tblPr?.firstChild(named: "tblInd"), indent.attribute("type").map({ $0 == "dxa" }) ?? true,
           let width = indent.attribute("w").flatMap({ Int($0) }), width != 0 {
            table.indent = width
        }
        if let position = tblPr?.firstChild(named: "tblpPr") {
            func points(_ name: String) -> Double { Double(position.attribute(name).flatMap(Int32.init) ?? 0) / 20 }
            table.position = Table.Position(
                horizontal: position.attribute("horzAnchor") ?? "text", vertical: position.attribute("vertAnchor") ?? "text",
                x: points("tblpX"), y: points("tblpY"), xSpec: position.attribute("tblpXSpec"), ySpec: position.attribute("tblpYSpec"),
                distances: WrapDistances(top: max(0, points("topFromText")), bottom: max(0, points("bottomFromText")),
                                         left: max(0, points("leftFromText")), right: max(0, points("rightFromText"))),
                allowsOverlap: tblPr?.firstChild(named: "tblOverlap")?.attribute("val") != "never"
            )
            if let angle = position.attribute("tableRotation").flatMap(Double.init), angle.isFinite {
                table.position?.rotation = angle.truncatingRemainder(dividingBy: 360)
            }
            switch position.attribute("tblpXSpec") {
            case "center": table.positionedAlignment = .center; table.indent = nil
            case "right", "outside": table.positionedAlignment = .trailing; table.indent = nil
            case "left", "inside": table.positionedAlignment = .leading; table.indent = nil
            default:
                if let x = position.attribute("tblpX").flatMap(Int32.init) {
                    table.positionedAlignment = .leading
                    table.alignment = nil
                    table.indent = max(0, Int(x) - (position.attribute("horzAnchor") == "page" ? pageLeft : 0))
                }
            }
        }
        table.originalXML = serialize(element)
        table.originalRows = rows
        table.gridChangeXML = element.firstChild(named: "tblGrid")?.firstChild(named: "tblGridChange").flatMap(serialize)
        table.originalGrid = grid
        table.originalPropertiesXML = table.preservedPropertiesXML
        return table
    }

    private func preferredWidth(_ width: XMLElement?) -> (Double?, Double?) {
        guard let width, let raw = width.attribute("w"),
              let value = Double(raw.hasSuffix("%") ? String(raw.dropLast()) : raw),
              value.isFinite, value >= 0.001 else { return (nil, nil) }
        switch width.attribute("type") ?? "dxa" {
        case "dxa": return (value / 20, nil)
        case "pct": return (nil, value / (raw.hasSuffix("%") ? 100 : 5000))
        default: return (nil, nil)
        }
    }

    private func cell(from element: XMLElement) -> TableCell {
        let tcPr = element.firstChild(named: "tcPr")
        var content = blocks(from: element.children.filter { $0.name != "tcPr" }).blocks
        // A cell must end in a paragraph.
        if case .paragraph = content.last {} else { content.append(.paragraph(Paragraph())) }
        var cell = TableCell(blocks: content)
        cell.preservedPropertiesXML = tcPr.flatMap { serialize($0) }
        cell.gridSpan = max(1, min(32767, Int(tcPr?.firstChild(named: "gridSpan")?.attribute("val") ?? "") ?? 1))
        switch tcPr?.firstChild(named: "textDirection")?.attribute("val") {
        case "tbRl", "tbRlV": cell.textDirection = .down
        case "btLr": cell.textDirection = .up
        default: break
        }
        if let merge = tcPr?.firstChild(named: "vMerge") {
            cell.verticalMerge = merge.attribute("val") == "restart" ? .restart : .continue
        }
        cell.shadingHex = tcPr?.firstChild(named: "shd").flatMap { PropertyReader.fill($0, colors: colors) }
        cell.shadingPattern = tcPr?.firstChild(named: "shd").flatMap { PropertyReader.pattern($0, colors: colors) }
        (cell.preferredWidth, cell.preferredFraction) = preferredWidth(tcPr?.firstChild(named: "tcW"))
        cell.noWrap = PropertyReader.isOn(tcPr?.firstChild(named: "noWrap")) == true
        cell.fitText = PropertyReader.isOn(tcPr?.firstChild(named: "tcFitText")) == true
        cell.borders = tcPr?.firstChild(named: "tcBorders").map { PropertyReader.tableBorders($0, colors: colors) }
        cell.verticalAlignment = tcPr?.firstChild(named: "vAlign")?.attribute("val")
            .flatMap(TableCell.VerticalAlignment.init(rawValue:))
        cell.margins = tcPr?.firstChild(named: "tcMar").map(PropertyReader.cellMargins)
        return cell
    }
}

// MARK: - Properties

private enum WordColors {
    static func palette(_ theme: XMLElement?, mapping: XMLElement?) -> [String: String] {
        guard let scheme = theme?.firstDescendant(atPath: "themeElements/clrScheme") else { return [:] }
        var base: [String: String] = [:]
        for entry in scheme.children {
            guard let hex = entry.firstChild(named: "srgbClr")?.attribute("val") ?? entry.firstChild(named: "sysClr")?.attribute("lastClr"),
                  hex.utf8.count == 6, UInt32(hex, radix: 16) != nil else { continue }
            base[entry.name] = hex.uppercased()
        }
        let names = ["dark1": "dk1", "dark2": "dk2", "light1": "lt1", "light2": "lt2",
                     "hyperlink": "hlink", "followedHyperlink": "folHlink"]
        var result = base
        for (role, key) in names { result[role] = base[key] }
        var roles = ["t1": "dark1", "t2": "dark2", "bg1": "light1", "bg2": "light2",
                     "hyperlink": "hyperlink", "followedHyperlink": "followedHyperlink"]
        for i in 1...6 { roles["accent\(i)"] = "accent\(i)" }
        let aliases = ["t1": "text1", "t2": "text2", "bg1": "background1", "bg2": "background2"]
        for (role, fallback) in roles {
            let key = mapping?.attribute(role) ?? fallback
            let hex = base[names[key] ?? key]
            result[aliases[role] ?? role] = hex
            if role == "t1" || role == "t2" { result[role == "t1" ? "tx1" : "tx2"] = hex }
            else { result[role] = hex }
        }
        return result
    }

    static func read(_ element: XMLElement?, _ key: String, in colors: [String: String]) -> String? {
        guard let element else { return nil }
        let prefix = key == "fill" ? "themeFill" : "theme"
        guard let role = element.attribute(key == "fill" ? "themeFill" : "themeColor"),
              let hex = colors[role], let rgb = UInt32(hex, radix: 16) else {
            return element.attribute(key).flatMap { $0 == "auto" ? nil : $0.uppercased() }
        }
        func factor(_ name: String) -> Double? {
            guard let raw = element.attribute(prefix + name), raw.utf8.count == 2, let byte = UInt8(raw, radix: 16) else { return nil }
            return Double(byte) / 255
        }
        let tint = factor("Tint")
        guard let amount = tint ?? factor("Shade") else { return hex }
        let components = [16, 8, 0].map { Double((rgb >> $0) & 255) / 255 }
        let light = ((components.min() ?? 0) + (components.max() ?? 0)) / 2
        let target = tint == nil ? light * amount : 1 - (1 - light) * amount
        // Preserve HSL hue and saturation as luminance changes.
        let scale = light == 0 || light == 1 ? 0 : min(target, 1 - target) / min(light, 1 - light)
        return components.map { channel in
            let adjusted = target + (channel - light) * scale
            return String(format: "%02X", Int((max(0, min(1, adjusted)) * 255).rounded()))
        }.joined()
    }
}

public enum PropertyReader: Sendable {
    static func noteSettings(_ element: XMLElement?) -> [NoteKind: NoteSettings] {
        var result: [NoteKind: NoteSettings] = [:]
        for kind in NoteKind.allCases {
            guard let properties = element?.firstChild(named: kind.rawValue + "Pr") else { continue }
            let start = properties.firstChild(named: "numStart")?.attribute("val").flatMap(UInt16.init)
            result[kind] = NoteSettings(position: properties.firstChild(named: "pos")?.attribute("val"),
                                        start: start.map(Int.init),
                                        restart: properties.firstChild(named: "numRestart")?.attribute("val"),
                                        format: properties.firstChild(named: "numFmt")?.attribute("val"))
        }
        return result
    }

    /// An OOXML on/off property: present means on, unless its value says otherwise.
    public static func isOn(_ element: XMLElement?) -> Bool? {
        guard let element else { return nil }
        guard let value = element.attribute("val") else { return true }
        return !["0", "false", "off", "none"].contains(value)
    }

    public static func paragraphProperties(from pPr: XMLElement, colors: [String: String] = [:]) -> ParagraphProperties {
        var result = ParagraphProperties()
        result.styleID = pPr.firstChild(named: "pStyle")?.attribute("val")
        result.alignment = pPr.firstChild(named: "jc")?.attribute("val").flatMap(ParagraphAlignment.init(ooxml:))
        if let numPr = pPr.firstChild(named: "numPr"),
           let id = numPr.firstChild(named: "numId")?.attribute("val").flatMap({ Int($0) }) {
            let level = numPr.firstChild(named: "ilvl")?.attribute("val").flatMap { Int($0) } ?? 0
            result.list = ListReference(numberingID: id, level: level)
        }
        if let spacing = pPr.firstChild(named: "spacing") {
            result.spacingBefore = spacing.attribute("before").flatMap { Int($0) }
            result.spacingAfter = spacing.attribute("after").flatMap { Int($0) }
            result.automaticBefore = spacing.attribute("beforeAutospacing").map { ["1", "true", "on"].contains($0) }
            result.automaticAfter = spacing.attribute("afterAutospacing").map { ["1", "true", "on"].contains($0) }
            if let line = spacing.attribute("line").flatMap({ Int($0) }) {
                let rule = spacing.attribute("lineRule").flatMap(LineSpacing.Rule.init(rawValue:)) ?? .auto
                result.lineSpacing = LineSpacing(line: line, rule: rule)
            }
        }
        if let ind = pPr.firstChild(named: "ind") {
            result.indentLeft = (ind.attribute("left") ?? ind.attribute("start")).flatMap { Int($0) }
            result.indentRight = (ind.attribute("right") ?? ind.attribute("end")).flatMap { Int($0) }
            if let hanging = ind.attribute("hanging").flatMap({ Int($0) }) {
                result.indentFirstLine = -hanging
            } else if let first = ind.attribute("firstLine").flatMap({ Int($0) }) {
                result.indentFirstLine = first
            }
        }
        result.suppressAutoHyphens = isOn(pPr.firstChild(named: "suppressAutoHyphens"))
        result.pageBreakBefore = isOn(pPr.firstChild(named: "pageBreakBefore"))
        result.outlineLevel = pPr.firstChild(named: "outlineLvl")?.attribute("val").flatMap { Int($0) }
        result.keepNext = isOn(pPr.firstChild(named: "keepNext"))
        result.keepLines = isOn(pPr.firstChild(named: "keepLines"))
        result.widowControl = isOn(pPr.firstChild(named: "widowControl"))
        result.contextualSpacing = isOn(pPr.firstChild(named: "contextualSpacing"))
        result.mirrorsIndents = isOn(pPr.firstChild(named: "mirrorIndents"))
        result.suppressesLineNumbers = isOn(pPr.firstChild(named: "suppressLineNumbers"))
        result.kinsoku = isOn(pPr.firstChild(named: "kinsoku"))
        result.spaceLatin = isOn(pPr.firstChild(named: "autoSpaceDE"))
        result.spaceDigits = isOn(pPr.firstChild(named: "autoSpaceDN"))
        result.rightToLeft = isOn(pPr.firstChild(named: "bidi"))
        result.snapsToGrid = isOn(pPr.firstChild(named: "snapToGrid"))
        result.shadingHex = pPr.firstChild(named: "shd").flatMap { fill($0, colors: colors) }
        result.shadingPattern = pPr.firstChild(named: "shd").flatMap { pattern($0, colors: colors) }
        if let pBdr = pPr.firstChild(named: "pBdr") {
            var borders = ParagraphBorders()
            borders.top = borderLine(pBdr.firstChild(named: "top"), colors: colors)
            borders.left = borderLine(pBdr.firstChild(named: "left") ?? pBdr.firstChild(named: "start"), colors: colors)
            borders.bottom = borderLine(pBdr.firstChild(named: "bottom"), colors: colors)
            borders.right = borderLine(pBdr.firstChild(named: "right") ?? pBdr.firstChild(named: "end"), colors: colors)
            borders.between = borderLine(pBdr.firstChild(named: "between"), colors: colors)
            result.borders = borders
        }
        if let tabs = pPr.firstChild(named: "tabs") {
            result.tabStops = tabs.children(named: "tab").compactMap { tab in
                guard let position = tab.attribute("pos").flatMap({ Int($0) }),
                      let alignment = tab.attribute("val").flatMap(TabStop.Alignment.init(ooxml:)) else { return nil }
                let leader = tab.attribute("leader").flatMap { $0 == "none" ? nil : $0 }
                return TabStop(position: position, alignment: alignment, leader: leader)
            }
        }
        if let frame = pPr.firstChild(named: "framePr"), let kind = frame.attribute("dropCap"), kind != "none" {
            result.dropCap = DropCap(inMargin: kind == "margin", lines: frame.attribute("lines").flatMap { Int($0) } ?? 3)
        }
        return result
    }

    /// Indents measured in characters and spacing measured in lines, which win over the measures beside
    /// them, as those measures: a character is as wide as the paragraph's type is high, and a line as
    /// tall as the document grid's, or 12 points without one.
    public static func applyCharacterUnits(
        from pPr: XMLElement, to properties: inout ParagraphProperties, fontSize: Int, linePitch: Int?
    ) {
        func hundredths(_ element: XMLElement?, _ names: [String]) -> Int? {
            names.lazy.compactMap { element?.attribute($0) }.first.flatMap { Int($0) }.flatMap { $0 == 0 ? nil : $0 }
        }
        let ind = pPr.firstChild(named: "ind")
        // Half-points to twips is tenfold; hundredths of a character make that a tenth.
        func characters(_ value: Int) -> Int { Int((Double(value) * Double(fontSize) / 10).rounded()) }
        if let left = hundredths(ind, ["leftChars", "startChars"]) { properties.indentLeft = characters(left) }
        if let right = hundredths(ind, ["rightChars", "endChars"]) { properties.indentRight = characters(right) }
        if let hanging = hundredths(ind, ["hangingChars"]) {
            properties.indentFirstLine = -characters(hanging)
        } else if let first = hundredths(ind, ["firstLineChars"]) {
            properties.indentFirstLine = characters(first)
        }
        let spacing = pPr.firstChild(named: "spacing")
        func lines(_ value: Int) -> Int { Int((Double(value) * Double(linePitch ?? 240) / 100).rounded()) }
        if properties.automaticBefore != true, let before = hundredths(spacing, ["beforeLines"]) { properties.spacingBefore = lines(before) }
        if properties.automaticAfter != true, let after = hundredths(spacing, ["afterLines"]) { properties.spacingAfter = lines(after) }
    }

    /// A border, unless it says there is none.
    public static func borderLine(_ element: XMLElement?, colors: [String: String] = [:]) -> BorderLine? {
        guard let element, let style = element.attribute("val"), style != "nil", style != "none" else { return nil }
        let color = WordColors.read(element, "color", in: colors)
        return BorderLine(
            style: style, size: element.attribute("sz").flatMap { Int($0) } ?? 4, colorHex: color,
            space: element.attribute("space").flatMap { Int($0) } ?? 0
        )
    }

    public static func runStyle(from rPr: XMLElement, colors: [String: String] = [:]) -> RunStyle {
        var result = RunStyle()
        result.characterStyleID = rPr.firstChild(named: "rStyle")?.attribute("val")
        if let fonts = rPr.firstChild(named: "rFonts") {
            // A theme font, where one is named, wins over the font beside it.
            func font(_ themes: [String], _ names: [String]) -> String? {
                if let theme = themes.lazy.compactMap({ fonts.attribute($0) }).first {
                    return theme.hasPrefix("major") ? RunStyle.majorThemeFont : RunStyle.minorThemeFont
                }
                return names.lazy.compactMap { fonts.attribute($0) }.first { !$0.isEmpty }
            }
            result.fontName = font(["asciiTheme", "hAnsiTheme"], ["ascii", "hAnsi"])
            result.eastAsianFontName = font(["eastAsiaTheme"], ["eastAsia"])
            result.complexScriptFontName = font(["cstheme", "csTheme"], ["cs"])
        }
        func halfPoints(_ value: String) -> Int? {
            Double(value).flatMap { Int(exactly: $0.rounded(.towardZero)) }
        }
        result.fontSize = rPr.firstChild(named: "sz")?.attribute("val").flatMap(halfPoints)
            .flatMap { $0 > 0 ? $0 : nil }
        result.isBold = isOn(rPr.firstChild(named: "b"))
        result.isItalic = isOn(rPr.firstChild(named: "i"))
        result.complexScriptBold = isOn(rPr.firstChild(named: "bCs"))
        result.complexScriptItalic = isOn(rPr.firstChild(named: "iCs"))
        result.complexScriptSize = rPr.firstChild(named: "szCs")?.attribute("val").flatMap(halfPoints)
            .flatMap { $0 > 0 ? $0 : nil }
        if isOn(rPr.firstChild(named: "rtl")) == true || isOn(rPr.firstChild(named: "cs")) == true {
            result.isBold = result.complexScriptBold ?? result.isBold
            result.isItalic = result.complexScriptItalic ?? result.isItalic
            result.fontName = result.complexScriptFontName ?? result.fontName
            result.fontSize = result.complexScriptSize ?? result.fontSize
        }
        result.underline = isOn(rPr.firstChild(named: "u"))
        if result.underline == true, let kind = rPr.firstChild(named: "u")?.attribute("val"), kind != "single" {
            result.underlineStyle = kind
        }
        result.isDoubleStruckThrough = isOn(rPr.firstChild(named: "dstrike"))
        result.smallCaps = isOn(rPr.firstChild(named: "smallCaps"))
        result.characterSpacing = rPr.firstChild(named: "spacing")?.attribute("val").flatMap { Int($0) }
        result.position = rPr.firstChild(named: "position")?.attribute("val").flatMap { Int($0) }
        result.outline = isOn(rPr.firstChild(named: "outline"))
        func points(_ node: XMLElement, _ key: String) -> Double {
            guard let value = node.attribute(key).flatMap(Int.init) else { return 0 }
            return min(144, max(0, Double(value) / 12_700))
        }
        func effectColor(_ node: XMLElement) -> String? {
            let color: String?
            if let scheme = node.firstChild(named: "schemeClr"), let key = scheme.attribute("val"), let hex = colors[key] {
                color = DrawingObjectReader.adjusted(hex, by: scheme)
            } else {
                color = DrawingObjectReader.color(in: node)
            }
            guard let color, color.utf8.count == 6, UInt32(color, radix: 16) != nil else { return nil }
            return color
        }
        for shadow in rPr.children(named: "shadow") {
            if shadow.children.isEmpty && shadow.attribute("dist") == nil && shadow.attribute("blurRad") == nil {
                result.shadow = isOn(shadow)
            } else {
                let angle = shadow.attribute("dir").flatMap(Int.init) ?? 0
                result.textShadow = ShapeShadow(blur: points(shadow, "blurRad"), distance: points(shadow, "dist"),
                                                direction: Double(angle % 21_600_000) / 60_000,
                                                colorHex: effectColor(shadow) ?? "000000", alpha: DrawingObjectReader.alpha(in: shadow))
            }
        }
        if let mirror = rPr.firstChild(named: "reflection") {
            func fraction(_ name: String, _ fallback: Double = 0, limit: Double = 1) -> Double {
                guard let raw = mirror.attribute(name) else { return fallback }
                let value = raw.hasSuffix("%") ? Double(raw.dropLast()).map { $0 / 100 } : Double(raw).map { $0 / 100_000 }
                guard let value, value.isFinite else { return fallback }
                return min(limit, max(limit == 1 ? 0 : -limit, value))
            }
            func angle(_ name: String) -> Double {
                Double((mirror.attribute(name).flatMap(Int.init) ?? 0) % 21_600_000) / 60_000
            }
            func skew(_ name: String) -> Double {
                tan(min(85, max(-85, angle(name))) * .pi / 180)
            }
            let alignment = mirror.attribute("algn") ?? "bl"
            let distance = points(mirror, "dist")
            let direction = angle("dir") * .pi / 180
            let start = fraction("stPos")
            result.reflection = .init(
                start: start, end: max(start, fraction("endPos")), startAlpha: fraction("stA"), endAlpha: fraction("endA"),
                fadeAngle: angle("fadeDir"), x: distance * cos(direction), y: distance * sin(direction),
                blur: points(mirror, "blurRad"), scaleX: fraction("sx", 1, limit: 10), scaleY: fraction("sy", -1, limit: 10),
                skewX: skew("kx"), skewY: skew("ky"),
                anchorX: alignment.hasSuffix("l") ? 0 : alignment.hasSuffix("r") && alignment != "ctr" ? 1 : 0.5,
                anchorY: alignment.hasPrefix("t") ? 0 : alignment.hasPrefix("b") ? 1 : 0.5
            )
        }
        if let glow = rPr.firstChild(named: "glow"), let color = effectColor(glow) {
            result.textGlow = ShapeGlow(radius: points(glow, "rad"), colorHex: color, alpha: DrawingObjectReader.alpha(in: glow))
        }
        if let outline = rPr.firstChild(named: "textOutline") {
            result.outline = outline.firstChild(named: "noFill") == nil
            let width = outline.attribute("w") == nil ? 0.75 : points(outline, "w")
            if let fill = outline.firstChild(named: "gradFill"),
               let gradient = DrawingObjectReader.gradient(fill, resolve: effectColor), let first = gradient.stops.first {
                result.textStroke = .init(width: width, colorHex: first.colorHex, alpha: first.alpha, gradient: gradient)
            } else if let fill = outline.firstChild(named: "solidFill"), let hex = effectColor(fill) {
                result.textStroke = .init(width: width, colorHex: hex, alpha: DrawingObjectReader.alpha(in: fill))
            }
        }
        result.emboss = isOn(rPr.firstChild(named: "emboss"))
        result.imprint = isOn(rPr.firstChild(named: "imprint"))
        result.isStruckThrough = isOn(rPr.firstChild(named: "strike"))
        result.colorHex = WordColors.read(rPr.firstChild(named: "color"), "val", in: colors)
        if let fill = rPr.firstChild(named: "textFill") {
            if let solid = fill.firstChild(named: "solidFill"), let hex = effectColor(solid) {
                result.colorHex = hex
                result.fillAlpha = DrawingObjectReader.alpha(in: solid)
            } else if let gradient = fill.firstChild(named: "gradFill") {
                result.textGradient = DrawingObjectReader.gradient(gradient, resolve: effectColor)
            } else if fill.firstChild(named: "noFill") != nil {
                result.fillAlpha = 0
            }
        }
        if let highlight = rPr.firstChild(named: "highlight")?.attribute("val"), highlight != "none" {
            result.highlight = highlight
        }
        result.verticalAlignment = rPr.firstChild(named: "vertAlign")?.attribute("val")
            .flatMap(RunStyle.VerticalPosition.init(rawValue:))
        result.allCaps = isOn(rPr.firstChild(named: "caps"))
        result.isHidden = isOn(rPr.firstChild(named: "vanish")) ?? isOn(rPr.firstChild(named: "specVanish"))
        result.underlineColorHex = WordColors.read(rPr.firstChild(named: "u"), "color", in: colors)
        if let border = rPr.firstChild(named: "bdr") {
            var line = borderLine(border, colors: colors) ?? BorderLine(style: "none")
            line.size = min(96, max(2, line.size))
            line.space = min(31, max(0, line.space))
            result.characterBorder = line
        }
        result.shadingHex = rPr.firstChild(named: "shd").flatMap { fill($0, colors: colors) }
        if let ligatures = rPr.firstChild(named: "ligatures")?.attribute("val")?.lowercased() {
            for (name, tag) in [("standard", "liga"), ("contextual", "clig"), ("historical", "hlig"), ("discretional", "dlig")] {
                result.fontFeatures[tag] = ligatures == "all" || ligatures.contains(name)
            }
        }
        if let form = rPr.firstChild(named: "numForm")?.attribute("val") {
            result.fontFeatures["lnum"] = form == "lining"
            result.fontFeatures["onum"] = form == "oldStyle"
        }
        if let spacing = rPr.firstChild(named: "numSpacing")?.attribute("val") {
            result.fontFeatures["tnum"] = spacing == "tabular"
            result.fontFeatures["pnum"] = spacing == "proportional"
        }
        if let alternates = isOn(rPr.firstChild(named: "cntxtAlts")) { result.fontFeatures["calt"] = alternates }
        for set in rPr.firstChild(named: "stylisticSets")?.children(named: "styleSet") ?? [] {
            if let id = set.attribute("id").flatMap(Int.init), (1...20).contains(id) {
                result.fontFeatures[id < 10 ? "ss0\(id)" : "ss\(id)"] = isOn(set)
            }
        }
        result.kerningThreshold = rPr.firstChild(named: "kern")?.attribute("val").flatMap(Int.init)
        result.emphasis = rPr.firstChild(named: "em")?.attribute("val")
        result.characterScale = rPr.firstChild(named: "w")?.attribute("val")
            .flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "%"))) }
            .flatMap { $0 > 0 ? min($0, 600) : nil }
        if let fit = rPr.firstChild(named: "fitText"), let width = fit.attribute("val").flatMap(Int.init), width > 0 {
            result.fitText = .init(width: min(width, 31680), id: fit.attribute("id"))
        }
        return result
    }

    /// `w:tblBorders` or `w:tcBorders`: each side that is named, with its line or with none.
    public static func tableBorders(_ element: XMLElement, colors: [String: String] = [:]) -> TableBorders {
        var borders = TableBorders()
        let names: [(String, TableBorders.Side)] = [
            ("top", .top), ("left", .left), ("start", .left), ("bottom", .bottom), ("right", .right), ("end", .right),
            ("insideH", .insideH), ("insideV", .insideV),
        ]
        for (name, side) in names {
            guard let line = element.firstChild(named: name) else { continue }
            borders.sides[side] = .some(borderLine(line, colors: colors))
        }
        return borders
    }

    /// `w:tblCellMar` or `w:tcMar`, where they are measured in twips.
    public static func cellMargins(_ element: XMLElement) -> CellMargins {
        func twips(_ names: [String]) -> Int? {
            names.lazy.compactMap { element.firstChild(named: $0) }.first.flatMap { side in
                (side.attribute("type") ?? "dxa") == "dxa" ? side.attribute("w").flatMap { Int($0) } : nil
            }
        }
        return CellMargins(
            top: twips(["top"]), left: twips(["left", "start"]), bottom: twips(["bottom"]), right: twips(["right", "end"])
        )
    }

    /// The colour of the first border that has one.
    public static func borderColor(_ borders: XMLElement, colors: [String: String] = [:]) -> String? {
        borders.children.lazy.compactMap { border -> String? in
            guard let color = WordColors.read(border, "color", in: colors),
                  !["nil", "none"].contains(border.attribute("val") ?? "nil") else { return nil }
            return color.uppercased()
        }.first
    }

    private static let stripes = [
        "horzStripe": "dkHorz", "vertStripe": "dkVert", "diagStripe": "dkUpDiag", "reverseDiagStripe": "dkDnDiag",
        "horzCross": "dkCross", "diagCross": "dkDiagCross", "thinHorzStripe": "horz", "thinVertStripe": "vert",
        "thinDiagStripe": "upDiag", "thinReverseDiagStripe": "dnDiag", "thinHorzCross": "cross", "thinDiagCross": "diagCross",
    ]

    static func pattern(_ shading: XMLElement, colors: [String: String] = [:]) -> ShapePattern? {
        guard let name = shading.attribute("val") else { return nil }
        let preset: String
        if let stripe = stripes[name] { preset = stripe }
        else if name.hasPrefix("pct"), let value = Int(name.dropFirst(3)), (1...99).contains(value) { preset = name }
        else { return nil }
        func color(_ key: String, fallback: String) -> String {
            guard let hex = WordColors.read(shading, key, in: colors), hex.count == 6, UInt32(hex, radix: 16) != nil else { return fallback }
            return hex.uppercased()
        }
        return ShapePattern(preset: preset, foregroundHex: color("color", fallback: "000000"), backgroundHex: color("fill", fallback: "FFFFFF"))
    }

    /// A shading's fill, unless it is automatic.
    public static func fill(_ shading: XMLElement, colors: [String: String] = [:]) -> String? {
        let background = WordColors.read(shading, "fill", in: colors)
        let pattern = shading.attribute("val") ?? "clear"
        if pattern == "nil" { return nil }
        let foreground = WordColors.read(shading, "color", in: colors) ?? "000000"
        if pattern == "solid" { return foreground }
        if stripes[pattern] != nil { return background ?? "FFFFFF" }
        guard pattern.hasPrefix("pct"), let percent = Int(pattern.dropFirst(3)), (0...100).contains(percent),
              let ink = UInt32(foreground, radix: 16), let paper = UInt32(background ?? "FFFFFF", radix: 16)
        else { return background }
        return [16, 8, 0].map { shift in
            let a = Int((ink >> shift) & 255), b = Int((paper >> shift) & 255)
            return String(format: "%02X", (a * percent + b * (100 - percent) + 50) / 100)
        }.joined()
    }

    /// `w:tblLook`, spelled either as flags in a hex value or as attributes.
    public static func tableLook(_ element: XMLElement?) -> TableLook {
        var look = TableLook()
        guard let element else { return look }
        if let value = element.attribute("val").flatMap({ Int($0, radix: 16) }) {
            look.firstRow = value & 0x0020 != 0
            look.lastRow = value & 0x0040 != 0
            look.firstColumn = value & 0x0080 != 0
            look.lastColumn = value & 0x0100 != 0
            look.bandedRows = value & 0x0200 == 0
            look.bandedColumns = value & 0x0400 == 0
        }
        func flag(_ name: String) -> Bool? { element.attribute(name).map { $0 == "1" || $0 == "true" || $0 == "on" } }
        look.firstRow = flag("firstRow") ?? look.firstRow
        look.lastRow = flag("lastRow") ?? look.lastRow
        look.firstColumn = flag("firstColumn") ?? look.firstColumn
        look.lastColumn = flag("lastColumn") ?? look.lastColumn
        look.bandedRows = flag("noHBand").map(!) ?? look.bandedRows
        look.bandedColumns = flag("noVBand").map(!) ?? look.bandedColumns
        return look
    }

    public static func hasVisibleBorders(_ borders: XMLElement) -> Bool {
        borders.children.contains { border in
            let value = border.attribute("val") ?? "nil"
            return value != "nil" && value != "none"
        }
    }
}

extension RunStyle {
    /// Stand-ins for the theme's fonts, resolved when the run is drawn.
    public static let majorThemeFont = "+major"
    public static let minorThemeFont = "+minor"
}

public enum StyleReader: Sendable {
    public static func styleSheet(from root: XMLElement, linePitch: Int? = nil, colors: [String: String] = [:]) -> StyleSheet {
        var sheet = StyleSheet()
        if let defaults = root.firstChild(named: "docDefaults") {
            if let rPr = defaults.firstDescendant(atPath: "rPrDefault/rPr") {
                sheet.defaultRunStyle = PropertyReader.runStyle(from: rPr, colors: colors)
            }
            if let pPr = defaults.firstDescendant(atPath: "pPrDefault/pPr") {
                sheet.defaultParagraphProperties = PropertyReader.paragraphProperties(from: pPr, colors: colors)
            }
        }
        let namespaces = root.namespaceDeclarations
        for element in root.children(named: "style") {
            guard var style = style(from: element, colors: colors) else { continue }
            style.isQuick = element.firstChild(named: "qFormat") != nil
            style.isHidden = PropertyReader.isOn(element.firstChild(named: "semiHidden")) ?? false
            style.paragraphPropertiesXML = element.firstChild(named: "pPr")
                .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) }
            style.runPropertiesXML = element.firstChild(named: "rPr")
                .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) }
            sheet.styles[style.id] = style
            if element.attribute("default") == "1" || element.attribute("default") == "true" {
                switch style.kind {
                case .paragraph: sheet.defaultParagraphStyleID = style.id
                case .character: sheet.defaultCharacterStyleID = style.id
                default: break
                }
            }
        }
        // Measures in characters need each style's type size, which its ancestors may give.
        for element in root.children(named: "style") {
            guard let id = element.attribute("styleId"), var style = sheet.styles[id], style.kind == .paragraph,
                  let pPr = element.firstChild(named: "pPr") else { continue }
            PropertyReader.applyCharacterUnits(
                from: pPr, to: &style.paragraphProperties,
                fontSize: sheet.resolvedRunStyle(RunStyle(), paragraphStyleID: id).fontSize ?? 22, linePitch: linePitch
            )
            style.originalParagraphProperties = style.paragraphProperties
            sheet.styles[id] = style
        }
        return sheet
    }

    /// The theme's fonts: the Latin ones, and for East Asian and complex script text the ones it names
    /// outright or for the script of the language the document is in (`w:themeFontLang`).
    public static func readThemeFonts(_ theme: XMLElement, language: XMLElement?, into sheet: inout StyleSheet) {
        func script(_ tag: String?, _ scripts: [(String, String)]) -> String? {
            guard let tag = tag?.lowercased() else { return nil }
            return scripts.first { tag.hasPrefix($0.0) }?.1
        }
        let eastAsian = script(language?.attribute("eastAsia"), [
            ("ja", "Jpan"), ("ko", "Hang"), ("zh-tw", "Hant"), ("zh-hk", "Hant"), ("zh-mo", "Hant"), ("zh-hant", "Hant"),
            ("zh", "Hans"),
        ])
        let complex = script(language?.attribute("bidi"), [
            ("ar", "Arab"), ("fa", "Arab"), ("ur", "Arab"), ("ps", "Arab"), ("he", "Hebr"), ("yi", "Hebr"),
            ("th", "Thai"), ("hi", "Deva"), ("mr", "Deva"), ("ne", "Deva"), ("bn", "Beng"), ("pa", "Guru"),
            ("gu", "Gujr"), ("or", "Orya"), ("ta", "Taml"), ("te", "Telu"), ("kn", "Knda"), ("ml", "Mlym"),
            ("si", "Sinh"), ("km", "Khmr"), ("lo", "Laoo"), ("my", "Mymr"), ("bo", "Tibt"),
        ])
        func font(_ role: String, _ kind: String, _ script: String?) -> String? {
            guard let fonts = theme.firstDescendant(atPath: "themeElements/fontScheme/\(role)") else { return nil }
            if let name = fonts.firstChild(named: kind)?.attribute("typeface"), !name.isEmpty { return name }
            guard let script else { return nil }
            return fonts.children(named: "font").first { $0.attribute("script") == script }?.attribute("typeface")
        }
        sheet.majorFont = font("majorFont", "latin", nil)
        sheet.minorFont = font("minorFont", "latin", nil)
        sheet.majorEastAsianFont = font("majorFont", "ea", eastAsian)
        sheet.minorEastAsianFont = font("minorFont", "ea", eastAsian)
        sheet.majorComplexScriptFont = font("majorFont", "cs", complex)
        sheet.minorComplexScriptFont = font("minorFont", "cs", complex)
    }

    public static func style(from element: XMLElement, colors: [String: String] = [:]) -> StyleSheet.Style? {
        guard let id = element.attribute("styleId"),
              let kind = StyleSheet.Style.Kind(rawValue: element.attribute("type") ?? "paragraph") else { return nil }
        var style = StyleSheet.Style(
            id: id, name: element.firstChild(named: "name")?.attribute("val") ?? id, kind: kind,
            basedOn: element.firstChild(named: "basedOn")?.attribute("val"),
            next: element.firstChild(named: "next")?.attribute("val")
        )
        if let pPr = element.firstChild(named: "pPr") {
            style.paragraphProperties = PropertyReader.paragraphProperties(from: pPr, colors: colors)
            style.paragraphProperties.styleID = nil
        }
        if let rPr = element.firstChild(named: "rPr") {
            style.runStyle = PropertyReader.runStyle(from: rPr, colors: colors)
            style.runStyle.characterStyleID = nil
        }
        style.originalParagraphProperties = style.paragraphProperties
        style.originalRunStyle = style.runStyle
        if let borders = element.firstDescendant(atPath: "tblPr/tblBorders") {
            style.hasTableBorders = PropertyReader.hasVisibleBorders(borders)
            style.tableBorderColorHex = PropertyReader.borderColor(borders, colors: colors)
            style.tableBorders = PropertyReader.tableBorders(borders, colors: colors)
        }
        style.tableRightToLeft = PropertyReader.isOn(element.firstDescendant(atPath: "tblPr/bidiVisual"))
        style.tableCellMargins = element.firstDescendant(atPath: "tblPr/tblCellMar").map(PropertyReader.cellMargins)
        if kind == .table {
            var whole = TableCondition(runStyle: style.runStyle, paragraphProperties: style.paragraphProperties)
            whole.fillHex = element.firstDescendant(atPath: "tcPr/shd").flatMap { PropertyReader.fill($0, colors: colors) }
            whole.shadingPattern = element.firstDescendant(atPath: "tcPr/shd").flatMap { PropertyReader.pattern($0, colors: colors) }
            whole.verticalAlignment = element.firstDescendant(atPath: "tcPr/vAlign")?.attribute("val")
                .flatMap(TableCell.VerticalAlignment.init(rawValue:))
            style.tableConditions[.wholeTable] = whole
            for part in element.children(named: "tblStylePr") {
                guard let type = part.attribute("type").flatMap(TableCondition.Kind.init(rawValue:)) else { continue }
                var condition = TableCondition()
                if let rPr = part.firstChild(named: "rPr") { condition.runStyle = PropertyReader.runStyle(from: rPr, colors: colors) }
                if let pPr = part.firstChild(named: "pPr") {
                    condition.paragraphProperties = PropertyReader.paragraphProperties(from: pPr, colors: colors)
                }
                condition.fillHex = part.firstDescendant(atPath: "tcPr/shd").flatMap { PropertyReader.fill($0, colors: colors) }
                condition.shadingPattern = part.firstDescendant(atPath: "tcPr/shd").flatMap { PropertyReader.pattern($0, colors: colors) }
                condition.borders = part.firstDescendant(atPath: "tcPr/tcBorders").map { PropertyReader.tableBorders($0, colors: colors) }
                condition.verticalAlignment = part.firstDescendant(atPath: "tcPr/vAlign")?.attribute("val")
                    .flatMap(TableCell.VerticalAlignment.init(rawValue:))
                style.tableConditions[type] = condition
            }
        }
        return style
    }

    public static func numbering(from root: XMLElement, colors: [String: String] = [:]) -> NumberingDefinitions {
        var result = NumberingDefinitions()
        // A definition that only names a list style uses the levels of the one that style is defined by.
        var styleDefinitions: [String: Int] = [:]
        var styleLinks: [Int: String] = [:]
        for abstract in root.children(named: "abstractNum") {
            guard let id = abstract.attribute("abstractNumId").flatMap({ Int($0) }) else { continue }
            var levels: [Int: NumberingDefinitions.ListLevel] = [:]
            for element in abstract.children(named: "lvl") {
                guard let index = element.attribute("ilvl").flatMap({ Int($0) }) else { continue }
                levels[index] = level(from: element, colors: colors)
            }
            result.abstracts[id] = levels
            if let name = abstract.firstChild(named: "styleLink")?.attribute("val") { styleDefinitions[name] = id }
            if let name = abstract.firstChild(named: "numStyleLink")?.attribute("val") { styleLinks[id] = name }
        }
        for (id, name) in styleLinks where result.abstracts[id]?.isEmpty ?? true {
            if let definition = styleDefinitions[name] { result.abstracts[id] = result.abstracts[definition] }
        }
        for instance in root.children(named: "num") {
            guard let id = instance.attribute("numId").flatMap({ Int($0) }),
                  let abstract = instance.firstChild(named: "abstractNumId")?.attribute("val").flatMap({ Int($0) })
            else { continue }
            result.instances[id] = abstract
            for override in instance.children(named: "lvlOverride") {
                guard let index = override.attribute("ilvl").flatMap({ Int($0) }) else { continue }
                if let own = override.firstChild(named: "lvl") {
                    result.levelOverrides[id, default: [:]][index] = level(from: own, colors: colors)
                }
                if let start = override.firstChild(named: "startOverride")?.attribute("val").flatMap({ Int($0) }) {
                    result.overrides[id, default: [:]][index] = start
                }
            }
        }
        return result
    }

    private static func level(from element: XMLElement, colors: [String: String] = [:]) -> NumberingDefinitions.ListLevel {
        let ind = element.firstDescendant(atPath: "pPr/ind")
        var level = NumberingDefinitions.ListLevel(
            format: element.firstChild(named: "numFmt")?.attribute("val") ?? "decimal",
            text: element.firstChild(named: "lvlText")?.attribute("val") ?? "",
            start: element.firstChild(named: "start")?.attribute("val").flatMap { Int($0) } ?? 1,
            indentLeft: (ind?.attribute("left") ?? ind?.attribute("start")).flatMap { Int($0) },
            hanging: ind?.attribute("hanging").flatMap { Int($0) }
        )
        if level.hanging == nil { level.firstLine = ind?.attribute("firstLine").flatMap { Int($0) } }
        switch element.firstChild(named: "lvlJc")?.attribute("val") {
        case "right", "end": level.alignment = .right
        case "center": level.alignment = .center
        default: break
        }
        level.suffix = element.firstChild(named: "suff")?.attribute("val")
            .flatMap(NumberingDefinitions.ListLevel.Suffix.init(rawValue:)) ?? .tab
        level.restartLevel = element.firstChild(named: "lvlRestart")?.attribute("val").flatMap { Int($0) }
        level.pictureID = element.firstChild(named: "lvlPicBulletId")?.attribute("val").flatMap(Int.init)
        level.isLegal = PropertyReader.isOn(element.firstChild(named: "isLgl")) ?? false
        if let rPr = element.firstChild(named: "rPr") {
            let style = PropertyReader.runStyle(from: rPr, colors: colors)
            if style != RunStyle() { level.markerStyle = style }
        }
        return level
    }
}

/// Where a floating drawing sits, and how text goes around it.
public enum DrawingReader: Sendable {
    static func pictureMatrix(_ blip: XMLElement) -> [Double]? {
        let identity: [Double] = [1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0]
        var matrix = identity
        func percentage(_ value: String?, fallback: Double = 0) -> Double {
            guard let value else { return fallback }
            let percent = value.hasSuffix("%")
            guard let number = Double(percent ? String(value.dropLast()) : value), number.isFinite else { return fallback }
            return min(1, max(-1, number / (percent ? 100 : 100_000)))
        }
        func channels(_ color: XMLElement) -> [Double]? {
            guard let hex = DrawingObjectReader.color(for: color), hex.count == 6, let rgb = Int(hex, radix: 16) else { return nil }
            return [16, 8, 0].map { Double((rgb >> $0) & 255) / 255 }
        }
        for effect in blip.children {
            switch effect.name {
            case "alphaModFix":
                matrix[18] *= max(0, percentage(effect.attribute("amt"), fallback: 1))
            case "lum":
                let brightness = percentage(effect.attribute("bright"))
                let contrast = percentage(effect.attribute("contrast"))
                let slope = contrast < 0 ? 1 + contrast : 1 / max(0.01, 1 - contrast)
                for row in [0, 5, 10] {
                    for index in row..<(row + 5) { matrix[index] *= slope }
                    matrix[row + 4] += (1 - slope) / 2 + brightness
                }
            case "grayscl", "duotone":
                var low = [0.0, 0, 0], high = [1.0, 1, 1]
                if effect.name == "duotone" {
                    guard effect.children.count == 2, let a = channels(effect.children[0]), let b = channels(effect.children[1]) else { continue }
                    low = a
                    high = b
                }
                for column in 0..<5 {
                    let gray = matrix[column] * 0.2126 + matrix[5 + column] * 0.7152 + matrix[10 + column] * 0.0722
                    for row in 0..<3 {
                        matrix[5 * row + column] = gray * (high[row] - low[row]) + (column == 4 ? low[row] : 0)
                    }
                }
            default: continue
            }
        }
        return matrix != identity && matrix.allSatisfy({ $0.isFinite && abs($0) <= 10_000 }) ? matrix : nil
    }

    public static func readPlacement(of anchor: XMLElement, into image: inout InlineImage) {
        if let list = anchor.firstDescendant(atPath: "docPr/extLst"),
           let item = list.children.first(where: { $0.attribute("uri") == "{377167CA-DC20-4CB4-A408-22BCA39FAD33}" }),
           let page = item.firstChild(named: "fixedPage")?.attribute("val").flatMap(Int.init), page >= 0 {
            image.page = page
        }
        image.stackingOrder = anchor.attribute("relativeHeight").flatMap(UInt32.init) ?? 0
        image.layoutInCell = !["0", "false", "off"].contains(anchor.attribute("layoutInCell") ?? "")
        image.allowsOverlap = !["0", "false", "off"].contains(anchor.attribute("allowOverlap") ?? "")
        func relative(_ axis: String, _ dimension: String) -> InlineImage.RelativeSize? {
            guard let size = anchor.firstChild(named: "sizeRel" + axis),
                  let origin = size.attribute("relativeFrom"),
                  let text = size.firstChild(named: "pct" + dimension)?.text.trimmed else { return nil }
            let fraction = text.hasSuffix("%") ? Double(text.dropLast()).map { $0 / 100 } : Double(text).map { $0 / 100_000 }
            guard let fraction, fraction > 0, fraction <= 10 else { return nil }
            return .init(origin: origin, factor: fraction)
        }
        image.relativeWidth = relative("H", "Width")
        image.relativeHeight = relative("V", "Height")
        let behind = ["1", "true", "on"].contains(anchor.attribute("behindDoc") ?? "")
        if anchor.firstChild(named: "wrapSquare") != nil {
            image.wrap = .square
        } else if anchor.firstChild(named: "wrapTight") != nil {
            image.wrap = .tight
        } else if anchor.firstChild(named: "wrapThrough") != nil {
            image.wrap = .through
        } else if anchor.firstChild(named: "wrapTopAndBottom") != nil {
            image.wrap = .topAndBottom
        } else {
            image.wrap = behind ? .behindText : .inFrontOfText
        }
        // The anchor's distances, or failing those, the wrapping element's.
        let wrapping = ["wrapSquare", "wrapTight", "wrapThrough", "wrapTopAndBottom"].lazy
            .compactMap { anchor.firstChild(named: $0) }.first
        func distance(_ name: String, _ fallback: Double) -> Double {
            guard let value = anchor.attribute(name) ?? wrapping?.attribute(name),
                  let emu = Double(value), emu >= 0 else { return fallback }
            return emu / 12_700
        }
        image.wrapSide = wrapping.flatMap { $0.attribute("wrapText") }.flatMap(WrapSide.init(rawValue:)) ?? .both
        let defaults = WrapDistances()
        image.wrapDistances = WrapDistances(
            top: distance("distT", defaults.top), bottom: distance("distB", defaults.bottom),
            left: distance("distL", defaults.left), right: distance("distR", defaults.right)
        )
        image.wrapPolygon = (wrapping?.name == "wrapTight" || wrapping?.name == "wrapThrough")
            ? wrapping?.firstChild(named: "wrapPolygon").flatMap(polygon(from:)) : nil
        if let horizontal = anchor.firstChild(named: "positionH") {
            image.isHorizontalFromPage = horizontal.attribute("relativeFrom") == "page"
            if let align = horizontal.firstChild(named: "align")?.text {
                image.alignment = ["center": .center, "right": .trailing, "outside": .trailing][align] ?? .leading
            } else {
                image.horizontalOffset = (Double(horizontal.firstChild(named: "posOffset")?.text ?? "") ?? 0) / 12_700
            }
        }
        if let vertical = anchor.firstChild(named: "positionV") {
            switch vertical.attribute("relativeFrom") {
            case "page", "topMargin": image.verticalAnchor = .page
            case "margin": image.verticalAnchor = .margin
            default: image.verticalAnchor = .paragraph
            }
            image.verticalOffset = (Double(vertical.firstChild(named: "posOffset")?.text ?? "") ?? 0) / 12_700
        }
    }

    /// `wp:wrapPolygon`'s start and the lines from it, as fractions of the picture.
    public static func polygon(from element: XMLElement) -> WrapPolygon? {
        let points = element.children.compactMap { point -> WrapPolygon.Point? in
            guard point.name == "start" || point.name == "lineTo",
                  let x = Double(point.attribute("x") ?? ""), let y = Double(point.attribute("y") ?? "") else { return nil }
            return WrapPolygon.Point(x: x / WrapPolygon.unitsPerPicture, y: y / WrapPolygon.unitsPerPicture)
        }
        guard points.count >= 3 else { return nil }
        return WrapPolygon(points: points, isEdited: ["1", "true", "on"].contains(element.attribute("edited") ?? ""))
    }
}

public enum NoteReader: Sendable {
    /// The notes in a footnotes or endnotes part, leaving out the separators Word keeps there.
    public static func notes(
        from root: XMLElement, kind: NoteKind, paragraph: ((XMLElement) -> Paragraph)? = nil
    ) -> [Note] {
        let namespaces = root.namespaceDeclarations
        return root.children(named: kind.rawValue).compactMap { element in
            guard let id = element.attribute("id"), element.attribute("type") == nil
                    || element.attribute("type") == "normal" else { return nil }
            let paragraphs = element.children(named: "p")
            let text = paragraphs.map { HeaderFooterReader.plainText(of: $0) }.joined(separator: "\n")
                // The text usually starts with a space after the note's number.
                .trimmingPrefix(" ")
            let firstRun = paragraphs.first?.children.first { $0.name == "r" && $0.firstChild(named: "t") != nil }
            // Kept formatted only when it is all paragraphs, and they read as the text does.
            var formatted = paragraph.map { read in paragraphs.map(read) } ?? []
            if element.children.contains(where: { $0.name != "p" })
                || FormattedText.plainText(of: formatted, skipsLeadingSpace: true) != text {
                formatted = []
            }
            return Note(
                kind: kind, id: id, text: String(text),
                paragraphPropertiesXML: paragraphs.first?.firstChild(named: "pPr")
                    .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) },
                runPropertiesXML: firstRun?.firstChild(named: "rPr")
                    .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) },
                originalXML: XMLLite.serialize(element, inheritedNamespaces: namespaces), originalText: String(text),
                paragraphs: formatted
            )
        }
    }
}

public enum CommentReader: Sendable {
    public static func comments(
        from root: XMLElement, extended: XMLElement?, paragraph: ((XMLElement) -> Paragraph)? = nil
    ) -> [Comment] {
        var states: [String: (done: Bool, parent: String?)] = [:]
        for entry in extended?.children(named: "commentEx") ?? [] {
            guard let paraID = entry.attribute("paraId") else { continue }
            states[paraID] = (entry.attribute("done") == "1", entry.attribute("paraIdParent"))
        }
        let namespaces = root.namespaceDeclarations
        return root.children(named: "comment").compactMap { element in
            guard let id = element.attribute("id") else { return nil }
            let paragraphs = element.children(named: "p")
            let text = paragraphs.map { HeaderFooterReader.plainText(of: $0) }.joined(separator: "\n")
            let paraID = paragraphs.last?.attribute("paraId")
            let state = paraID.flatMap { states[$0] }
            var formatted = paragraph.map { read in paragraphs.map(read) } ?? []
            if element.children.contains(where: { $0.name != "p" }) || FormattedText.plainText(of: formatted) != text {
                formatted = []
            }
            return Comment(
                id: id, author: element.attribute("author") ?? "", initials: element.attribute("initials"),
                date: element.attribute("date"), text: text, paraID: paraID, isDone: state?.done ?? false,
                parentParaID: state?.parent,
                originalXML: XMLLite.serialize(element, inheritedNamespaces: namespaces), originalText: text,
                paragraphs: formatted
            )
        }
    }
}

public enum PageSetupReader: Sendable {
    public static func pageSetup(from sectPr: XMLElement, colors: [String: String] = [:]) -> PageSetup {
        var setup = PageSetup()
        func value(_ element: XMLElement?, _ name: String) -> Int? {
            guard let raw = element?.attribute(name) else { return nil }
            let scale: Double
            switch raw.suffix(2) {
            case "in": scale = 1440
            case "cm": scale = 1440 / 2.54
            case "mm": scale = 1440 / 25.4
            case "pt": scale = 20
            case "pc", "pi": scale = 240
            default: scale = 1
            }
            let number = scale == 1 ? raw : String(raw.dropLast(2))
            guard let amount = Double(number), let twips = Int32(exactly: (amount * scale).rounded()), twips != .min else { return nil }
            return Int(twips)
        }
        let size = sectPr.firstChild(named: "pgSz")
        setup.width = value(size, "w") ?? setup.width
        setup.height = value(size, "h") ?? setup.height
        let margins = sectPr.firstChild(named: "pgMar")
        // Negative top and bottom margins mean "regardless of the header"; the size is what counts.
        setup.marginTop = abs(value(margins, "top") ?? setup.marginTop)
        setup.marginBottom = abs(value(margins, "bottom") ?? setup.marginBottom)
        setup.marginLeft = value(margins, "left") ?? value(margins, "start") ?? setup.marginLeft
        setup.marginRight = value(margins, "right") ?? value(margins, "end") ?? setup.marginRight
        setup.formProtected = PropertyReader.isOn(sectPr.firstChild(named: "formProt"))
        setup.noteSettings = PropertyReader.noteSettings(sectPr)
        setup.verticalAlignment = sectPr.firstChild(named: "vAlign")?.attribute("val")
            .flatMap(PageSetup.VerticalAlignment.init(rawValue:)) ?? .top
        setup.gutter = max(0, value(margins, "gutter") ?? 0)
        setup.rightToLeft = PropertyReader.isOn(sectPr.firstChild(named: "bidi")) == true
        setup.textDirection = sectPr.firstChild(named: "textDirection")?.attribute("val")
            .flatMap(PageSetup.TextDirection.init(rawValue:)) ?? .horizontal
        setup.rightGutter = PropertyReader.isOn(sectPr.firstChild(named: "rtlGutter")) == true
        setup.headerDistance = value(margins, "header") ?? setup.headerDistance
        setup.footerDistance = value(margins, "footer") ?? setup.footerDistance
        for reference in sectPr.children where reference.name == "headerReference" || reference.name == "footerReference" {
            guard let id = reference.attribute("id") else { continue }
            let kind = reference.attribute("type").flatMap(HeaderFooterKind.init(rawValue:)) ?? .default
            if reference.name == "headerReference" {
                setup.headerFooters.headers[kind] = id
            } else {
                setup.headerFooters.footers[kind] = id
            }
        }
        setup.headerFooters.titlePage = PropertyReader.isOn(sectPr.firstChild(named: "titlePg")) ?? false
        setup.start = sectPr.firstChild(named: "type")?.attribute("val").flatMap(SectionStart.init(rawValue:)) ?? .nextPage
        if let columns = sectPr.firstChild(named: "cols") {
            setup.columns = max(1, columns.attribute("num").flatMap { UInt16($0) }.map(Int.init) ?? 1)
            setup.columnSpacing = value(columns, "space") ?? setup.columnSpacing
            // Columns of their own widths, each with the space after it.
            if let equal = columns.attribute("equalWidth"), ["0", "false", "off"].contains(equal) {
                let sizes = columns.children(named: "col").compactMap { column -> PageSetup.ColumnSize? in
                    guard let width = value(column, "w") else { return nil }
                    return PageSetup.ColumnSize(width: width, space: value(column, "space") ?? 0)
                }
                if sizes.count > 1 {
                    setup.columnSizes = sizes
                    setup.columns = sizes.count
                }
            }
        }
        setup.pageNumberFormat = sectPr.firstChild(named: "pgNumType")?.attribute("fmt").flatMap { $0 == "decimal" ? nil : $0 }
        setup.pageNumberStart = sectPr.firstChild(named: "pgNumType")?.attribute("start").flatMap { Int($0) }
        if let numbers = sectPr.firstChild(named: "pgNumType"),
           let level = numbers.attribute("chapStyle").flatMap({ Int($0) }), (1...9).contains(level) {
            setup.chapterNumbering = PageSetup.ChapterNumbering(
                headingLevel: level, separator: PageSetup.ChapterNumbering.separator(numbers.attribute("chapSep"))
            )
        }
        if let numbers = sectPr.firstChild(named: "lnNumType"),
           let countBy = numbers.attribute("countBy").flatMap({ Int($0) }), countBy > 0 {
            setup.lineNumbering = LineNumbering(
                countBy: countBy,
                // Word stores one less than the first number.
                start: (numbers.attribute("start").flatMap { Int($0) } ?? 0) + 1,
                restart: numbers.attribute("restart").flatMap(LineNumbering.Restart.init(rawValue:)) ?? .newPage,
                distance: numbers.attribute("distance").flatMap { Double($0) }.map { $0 / 20 } ?? 18
            )
        }
        if let borders = sectPr.firstChild(named: "pgBorders") {
            var result = PageBorders(
                fromPageEdge: borders.attribute("offsetFrom") == "page",
                display: borders.attribute("display").flatMap(PageBorders.Display.init(rawValue:)) ?? .allPages
            )
            for (side, names) in [(PageBorders.Side.top, ["top"]), (.left, ["left", "start"]), (.bottom, ["bottom"]), (.right, ["right", "end"])] {
                guard let line = names.lazy.compactMap({ borders.firstChild(named: $0) }).first,
                      let style = line.attribute("val"), !["nil", "none"].contains(style) else { continue }
                result.lines[side] = PageBorders.Line(
                    style: style,
                    // Eighths of a point.
                    width: max(0.25, (Double(line.attribute("sz") ?? "") ?? 4) / 8),
                    colorHex: WordColors.read(line, "color", in: colors),
                    space: Double(line.attribute("space") ?? "") ?? 0
                )
            }
            if !result.lines.isEmpty { setup.pageBorders = result }
        }
        if let grid = sectPr.firstChild(named: "docGrid"), ["lines", "linesAndChars", "snapToChars"].contains(grid.attribute("type") ?? ""),
           let pitch = value(grid, "linePitch"), pitch > 0 {
            setup.linePitch = pitch
        }
        setup.originalHeaderFooters = setup.headerFooters
        return setup
    }
}

extension WordDocument {
    public static var marginsHeading: String { String(localized: "Margins.Title", bundle: .engine) }

    public var marginFields: [WordFormField] {
        var seen = Set<String>()
        var fields: [WordFormField] = []
        for id in headerFooters.keys.sorted() {
            guard let part = headerFooters[id] else { continue }
            let runs: [String]
            if pagesSource?.body != nil {
                runs = pagesMarginRuns(id).map(\.text)
            } else {
                guard !part.isEdited, let path = part.partPath, seen.insert(path).inserted else { continue }
                runs = part.editableRuns.isEmpty ? [""] : part.editableRuns
            }
            let title = part.isFooter ? String(localized: "Margins.Footer", bundle: .engine) : String(localized: "Margins.Header", bundle: .engine)
            for (index, value) in runs.enumerated() {
                fields.append(WordFormField(id: "margin/\(index)/\(id)", title: "\(title) · \(fields.count + 1)", kind: .text,
                                            value: value, locked: protection != nil))
            }
        }
        return fields
    }

    mutating func editMargin(_ key: String, value: String) -> Bool {
        let pieces = key.split(separator: "/", maxSplits: 2)
        guard protection == nil, pieces.count == 3, let index = Int(pieces[1]),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF }) else { return false }
        if pagesSource?.body != nil { return editPagesMargin(String(pieces[2]), index: index, value: value) }
        return changeMargin(String(pieces[2])) { root in
            let nodes = HeaderFooterReader.editableText(in: root)
            let node: XMLElement
            if nodes.isEmpty && index == 0 {
                let paragraph = Self.lastMarginParagraph(root)
                let run = XMLElement.word("r")
                node = .word("t")
                run.insertChild(node, at: 0)
                paragraph.insertChild(run, at: paragraph.children.count)
            } else {
                guard nodes.indices.contains(index) else { return false }
                node = nodes[index]
            }
            node.setText(value)
            node.setAttribute("xml:space", "preserve")
            return true
        }
    }

    private static func lastMarginParagraph(_ root: XMLElement) -> XMLElement {
        if let paragraph = root.children.last, paragraph.name == "p" { return paragraph }
        let paragraph = XMLElement.word("p")
        root.insertChild(paragraph, at: root.children.count)
        return paragraph
    }

    @discardableResult
    public mutating func appendMarginNumber(_ id: String, total: Bool) -> Bool {
        changeMargin(id) { root in
            let paragraph = Self.lastMarginParagraph(root)
            let field = XMLElement.word("fldSimple", ["instr": total ? " NUMPAGES " : " PAGE "])
            let run = XMLElement.word("r")
            let result = XMLElement.word("t")
            result.setText("1")
            run.insertChild(result, at: 0)
            field.insertChild(run, at: 0)
            paragraph.insertChild(field, at: paragraph.children.count)
            return true
        }
    }

    @discardableResult
    public mutating func alignMargin(_ id: String, to alignment: ParagraphAlignment) -> Bool {
        changeMargin(id) { root in
            let paragraphs = root.children(named: "p")
            for paragraph in paragraphs {
                let properties = paragraph.firstChild(named: "pPr") ?? .word("pPr")
                if properties.parent == nil { paragraph.insertChild(properties, at: 0) }
                properties.children(named: "jc").forEach(properties.removeChild)
                properties.insertChild(.word("jc", ["val": alignment.rawValue]), at: properties.children.count)
                properties.sortChildren(by: DOCXPatcher.paragraphPropertyOrder)
            }
            return !paragraphs.isEmpty
        }
    }

    private mutating func changeMargin(_ id: String, change: (XMLElement) -> Bool) -> Bool {
        guard protection == nil, let part = headerFooters[id], !part.isEdited, let path = part.partPath,
              let data = package.parts[path], let root = try? XMLLite.parse(data),
              HeaderFooterReader.editableText(in: root).map(\.text) == part.editableRuns else { return false }
        if root.namespaceDeclarations["w"] == nil { root.declareNamespaces(["w": OOXML.wordNamespace]) }
        guard change(root), let xml = XMLLite.serialize(root) else { return false }
        let relationships = package.seen(fromPartAt: path).relationships
        let context = ReadContext(namespaces: root.namespaceDeclarations, relationships: relationships, styles: styles,
                                  drawings: DrawingObjectReader.Package(parts: package.parts, relationships: relationships, documentPath: path))
        var updated = HeaderFooterReader.text(from: root)
        updated.partPath = path
        updated.watermark = HeaderFooterReader.watermark(in: root)
        updated.blocks = context.blocks(from: root.children).blocks
        package.parts[path] = Data(xml.utf8)
        for id in headerFooters.keys where headerFooters[id]?.partPath == path {
            updated.isFooter = headerFooters[id]?.isFooter == true
            headerFooters[id] = updated
        }
        return true
    }
}

public enum HeaderFooterReader: Sendable {
    static func editableText(in root: XMLElement) -> [XMLElement] {
        var result: [XMLElement] = []
        var depth = 0
        func visit(_ node: XMLElement) {
            switch node.name {
            case "hdr", "ftr", "tbl", "tr", "tc", "p", "hyperlink", "r":
                node.children.forEach(visit)
            case "fldChar":
                if node.attribute("fldCharType") == "begin" { depth += 1 }
                if node.attribute("fldCharType") == "end" { depth = max(0, depth - 1) }
            case "t" where depth == 0 && node.parent?.name == "r":
                result.append(node)
            default: break
            }
        }
        visit(root)
        return result
    }

    public static func template(_ text: HeaderFooterText, document: WordDocument, width: Double) -> [Block] {
        var environment = FieldEnvironment()
        environment.marginTemplate = true
        environment.properties = document.fieldProperties
        environment.styleReference = { style, _, last in
            text.styleReferences.first { $0.style == style && $0.last == last }?.token
        }
        let input = blocks(of: text, styles: document.styles)
        return resolved(Fields.update(input, environment: environment), environment: environment, width: width)
    }

    /// The blocks with their simple fields worked out as their other fields are, and nothing
    /// standing in for what is not drawn.
    static func resolved(_ blocks: [Block], environment: FieldEnvironment, width: Double) -> [Block] {
        var sequences: [String: Int] = [:]
        func resolve(_ blocks: [Block]) -> [Block] {
            blocks.map { block in
                switch block {
                case .paragraph(var paragraph):
                    for index in paragraph.inlines.indices {
                        switch paragraph.inlines[index].content {
                        case .runChild(let xml, _) where xml.contains("ptab"):
                            guard let tab = try? XMLLite.parse(Data(xml.utf8)), tab.name == "ptab",
                                  let alignment = tab.attribute("alignment").flatMap(TabStop.Alignment.init(rawValue:)) else { continue }
                            let indented = tab.attribute("relativeTo") == "indent"
                            let left = indented ? Double(paragraph.properties.indentLeft ?? 0) : 0
                            let right = width * 20 - (indented ? Double(paragraph.properties.indentRight ?? 0) : 0)
                            let position = alignment == .center ? (left + right) / 2 : alignment == .right ? right : left
                            guard let twips = Int(exactly: position.rounded()) else { continue }
                            let stop = TabStop(position: twips, alignment: alignment, leader: tab.attribute("leader"))
                            paragraph.properties.tabStops = (paragraph.properties.tabStops ?? []).filter { $0.position != twips } + [stop]
                            paragraph.inlines[index].content = .tab
                        case .runChild(let xml, "\u{25A2}"?):
                            paragraph.inlines[index].content = .runChild(xml: xml, display: nil)
                        case .paragraphChild(let xml, _):
                            guard !xml.contains("fldLock=\"1\""), !xml.contains("fldLock=\"true\""), !xml.contains("fldLock=\"on\""),
                                  let match = xml.firstMatch(of: #/^<(?:[\w.\-]+:)?fldSimple\s[^>]*?instr="([^"]*)"/#),
                                  let result = Fields.result(
                                      of: Fields.words(XMLLite.unescape(String(match.output.1))), paragraph: paragraph,
                                      environment: environment, bookmarks: [:], sequences: &sequences
                                  ) else { continue }
                            paragraph.inlines[index].content = .paragraphChild(xml: xml, display: result)
                            paragraph.inlines[index].displayRuns = nil
                        default: continue
                        }
                    }
                    return .paragraph(paragraph)
                case .table(var table):
                    for row in table.rows.indices {
                        for cell in table.rows[row].cells.indices {
                            table.rows[row].cells[cell].blocks = resolve(table.rows[row].cells[cell].blocks)
                        }
                    }
                    return .table(table)
                case .preserved(var preserved):
                    preserved.content = resolve(preserved.content)
                    return .preserved(preserved)
                }
            }
        }
        return resolve(blocks)
    }

    /// A header or footer part's text, with page number fields as placeholders.
    public static func text(from root: XMLElement) -> HeaderFooterText {
        let paragraphs = root.children.filter { $0.name == "p" || $0.name == "sdt" || $0.name == "tbl" }
        let lines = paragraphs.map { fieldAwareText(of: $0) }.filter { !$0.trimmed.isEmpty }
        let alignment = paragraphs.lazy.compactMap {
            $0.firstDescendant(atPath: "pPr/jc")?.attribute("val").flatMap(ParagraphAlignment.init(ooxml:))
        }.first ?? .leading
        var text = HeaderFooterText(text: lines.joined(separator: "\n"), alignment: alignment)
        var references: [HeaderFooterText.StyleReference] = []
        let template = paragraphs.map { paragraph in
            fieldAwareText(of: paragraph) { style, last in
                let token = "{STYLEREF_\(references.count)}"
                references.append(.init(style: style, last: last, token: token))
                return token
            }
        }
        if !references.isEmpty {
            text.styleReferences = references
            text.runningTemplate = template.filter { !$0.trimmed.isEmpty }.joined(separator: "\n")
        }
        let namespaces = root.namespaceDeclarations
        let first = root.children.first { $0.name == "p" }
        text.paragraphPropertiesXML = first?.firstChild(named: "pPr")
            .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) }
        text.runPropertiesXML = first.flatMap { firstTextRun(in: $0) }?.firstChild(named: "rPr")
            .flatMap { XMLLite.serialize($0, inheritedNamespaces: namespaces) }
        text.editableRuns = editableText(in: root).map(\.text)
        text.hasRichContent = paragraphs.count > 1 || text.editableRuns.count > 1 || paragraphs.contains {
            $0.name != "p" || containsDrawing($0) || $0.children.contains { child in
                child.name != "pPr" && (child.name != "r" || child.children.contains { !["rPr", "t", "tab"].contains($0.name) })
            }
        }
        return text
    }

    /// What a header or footer draws: its content as read, or, once its text is changed or
    /// where it was made in Libretto, the paragraphs that text is written as.
    public static func blocks(of text: HeaderFooterText, styles: StyleSheet) -> [Block] {
        if !text.isEdited, !text.blocks.isEmpty { return text.blocks }
        let styleName = text.isFooter ? "footer" : "header"
        let styleID = styles.styles.values.first { $0.kind == .paragraph && $0.name.lowercased() == styleName }?.id
        let declarations = OOXML.standardNamespaces.sorted { $0.key < $1.key }.map { " xmlns:\($0.key)=\"\($0.value)\"" }.joined()
        guard let root = try? XMLLite.parse(Data(
            "<w:hdr\(declarations)>\(HeaderFooterWriter.paragraphsXML(text, styleID: styleID))</w:hdr>".utf8
        )) else { return [] }
        let context = ReadContext(
            namespaces: root.namespaceDeclarations, relationships: [:], styles: styles,
            drawings: DrawingObjectReader.Package(parts: [:], relationships: [:], documentPath: "")
        )
        return context.blocks(from: root.children).blocks
    }

    /// The text watermark a header carries: an old-style shape whose outline is the text itself.
    public static func watermark(in root: XMLElement) -> Watermark? {
        func find(_ element: XMLElement, shape: XMLElement?) -> (XMLElement, XMLElement)? {
            if element.name == "textpath", let shape, element.attribute("string")?.isEmpty == false { return (shape, element) }
            let shape = element.name == "shape" ? element : shape
            for child in element.children {
                if let found = find(child, shape: shape) { return found }
            }
            return nil
        }
        guard let (shape, path) = find(root, shape: nil), let text = path.attribute("string") else { return nil }
        func declarations(_ style: String?) -> [String: String] {
            var result: [String: String] = [:]
            for declaration in (style ?? "").split(separator: ";") {
                let pair = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if pair.count == 2 { result[pair[0].lowercased()] = pair[1] }
            }
            return result
        }
        let style = declarations(shape.attribute("style"))
        var watermark = Watermark(text: text)
        watermark.width = style["width"].flatMap(ReadContext.points(fromCSS:)) ?? 0
        watermark.height = style["height"].flatMap(ReadContext.points(fromCSS:)) ?? 0
        watermark.rotation = style["rotation"].flatMap { Double($0) } ?? 0
        watermark.fontName = declarations(path.attribute("style"))["font-family"]?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        if let color = shape.attribute("fillcolor")?.split(separator: " ").first.map(String.init) {
            let names = ["silver": "C0C0C0", "black": "000000", "red": "FF0000", "gray": "808080", "blue": "0000FF"]
            let hex = color.hasPrefix("#") ? String(color.dropFirst()).uppercased() : names[color.lowercased()]
            if let hex, hex.count == 6 { watermark.colorHex = hex }
            if let hex, hex.count == 3 { watermark.colorHex = hex.map { "\($0)\($0)" }.joined() }
        }
        if let opacity = shape.firstChild(named: "fill")?.attribute("opacity") {
            if opacity.hasSuffix("f") {
                watermark.opacity = (Double(opacity.dropLast()) ?? 32_768) / 65_536
            } else if let value = Double(opacity) {
                watermark.opacity = value
            }
        }
        return watermark
    }

    private static func firstTextRun(in element: XMLElement) -> XMLElement? {
        for child in element.children {
            if child.name == "r", child.firstChild(named: "t") != nil { return child }
            if child.name != "pPr", let found = firstTextRun(in: child) { return found }
        }
        return nil
    }

    private static func containsDrawing(_ element: XMLElement) -> Bool {
        element.children.contains { ["drawing", "pict", "object", "AlternateContent"].contains($0.name) || containsDrawing($0) }
    }

    /// Text with `PAGE` and `NUMPAGES` fields replaced by placeholders, since
    /// the result Word last stored is only right for one page.
    private static func fieldAwareText(of element: XMLElement, styleToken: ((String, Bool) -> String)? = nil) -> String {
        var output = ""
        var instruction = ""
        var locked = false
        func placeholder(for code: String) -> String? {
            guard !locked else { return nil }
            let words = Fields.words(code)
            switch words.first?.uppercased() {
            case "PAGE": return HeaderFooterText.pageNumberPlaceholder
            case "NUMPAGES", "SECTIONPAGES": return HeaderFooterText.pageCountPlaceholder
            case "STYLEREF" where words.count > 1: return styleToken?(words[1], words.contains("\\l"))
            default: return nil
            }
        }
        // Inside a field: collecting its code, then skipping its stale result.
        var state: (inCode: Bool, skippingResult: Bool) = (false, false)
        func visit(_ node: XMLElement) {
            switch node.name {
            case "rt": return
            case "fldChar":
                switch node.attribute("fldCharType") {
                case "begin":
                    locked = ["1", "on", "true"].contains(node.attribute("fldLock") ?? "")
                    state = (true, false)
                    instruction = ""
                case "separate":
                    state.inCode = false
                    if let placeholder = placeholder(for: instruction) {
                        output += placeholder
                        state.skippingResult = true
                    }
                case "end":
                    if state.inCode, let placeholder = placeholder(for: instruction) { output += placeholder }
                    state = (false, false)
                    locked = false
                default: break
                }
            case "instrText":
                instruction += node.text
            case "fldSimple":
                if !["1", "on", "true"].contains(node.attribute("fldLock") ?? ""),
                   let placeholder = placeholder(for: node.attribute("instr") ?? "") {
                    output += placeholder
                } else {
                    node.children.forEach(visit)
                }
            case "t":
                if !state.inCode && !state.skippingResult { output += node.text }
            case "tab", "ptab":
                if !state.inCode && !state.skippingResult { output += "\t" }
            default:
                node.children.forEach(visit)
            }
        }
        visit(element)
        return output
    }

    /// Every `w:t` (and equation text) inside an element, in order.
    public static func plainText(of element: XMLElement) -> String {
        var output = ""
        func visit(_ node: XMLElement) {
            switch node.name {
            case "t", "delText": if node.name == "t" { output += node.text }
            case "tab": output += "\t"
            case "br", "cr": output += "\n"
            case "instrText", "rPr", "pPr", "rt": return
            case "p" where !output.isEmpty: output += "\n"; node.children.forEach(visit)
            default: node.children.forEach(visit)
            }
        }
        visit(element)
        return output
    }
}

/// Puts adjacent text with the same formatting into one piece, so the same
/// content always reads back the same however the file happened to split it.
public enum InlineNormalizer: Sendable {
    public static func normalized(_ inlines: [Inline]) -> [Inline] {
        var result: [Inline] = []
        result.reserveCapacity(inlines.count)
        for inline in inlines {
            if case .text(let text) = inline.content, let last = result.last,
               case .text(let previous) = last.content,
               last.format == inline.format, last.hyperlink == inline.hyperlink, last.revision == inline.revision {
                result[result.count - 1].content = .text(previous + text)
            } else {
                result.append(inline)
            }
        }
        return result
    }
}

extension DOCXReader {
    static func tableLayout(_ xml: String, styles: StyleSheet) -> Table? {
        let bindings = DOCXPatcher.namespaceBindings(for: xml)
        guard let root = XMLLite.fragment(xml, namespaces: bindings) else { return nil }
        let context = ReadContext(namespaces: bindings, relationships: [:], styles: styles,
                                  drawings: .init(parts: [:], relationships: [:], documentPath: "word/document.xml"))
        return context.table(from: root)
    }

    private static func formElement(_ xml: String, package: DocumentPackage, styles: StyleSheet) -> (ReadContext, XMLElement)? {
        let bindings = DOCXPatcher.namespaceBindings(for: xml).merging(package.namespaces) { _, actual in actual }
        guard let element = XMLLite.fragment(xml, namespaces: bindings) else { return nil }
        let context = ReadContext(namespaces: bindings, relationships: package.relationships, styles: styles,
                                  drawings: .init(parts: package.parts, relationships: package.relationships, documentPath: package.documentPath))
        return (context, element)
    }

    static func formInline(_ xml: String, package: DocumentPackage, styles: StyleSheet) -> Inline? {
        guard let (context, element) = formElement(xml, package: package, styles: styles), element.name == "sdt" else { return nil }
        return context.inlines(from: element, hyperlink: nil, revision: nil).first
    }

    static func formContent(_ xml: String, package: DocumentPackage, styles: StyleSheet) -> PreservedBlock? {
        guard let (context, element) = formElement(xml, package: package, styles: styles) else { return nil }
        guard case .preserved(let block) = context.blocks(from: [element]).blocks.first else { return nil }
        return block
    }
}
