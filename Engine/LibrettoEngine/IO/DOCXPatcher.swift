import Foundation

/// Edits kept property elements in place: only what changed is touched, so
/// whatever else the file said about a paragraph or run survives the edit.
public enum DOCXPatcher: Sendable {
    // MARK: - Fragments

    /// Parses a fragment that was written out relying on the document's own
    /// namespace declarations, edits it, and writes it back the same way.
    ///
    /// Every prefix the fragment uses is bound for the parse and treated as in
    /// scope for the write, so no declarations are added: the fragment goes
    /// back into a document that already declares them.
    public static func editing(_ xml: String, _ edit: (XMLElement) -> Void) -> String? {
        let namespaces = namespaceBindings(for: xml)
        guard let element = XMLLite.fragment(xml, namespaces: namespaces) else { return nil }
        edit(element)
        return XMLLite.serialize(element, inheritedNamespaces: namespaces)
    }

    /// Bindings for just the prefixes a fragment uses: the destination's own
    /// where it has them, so grafting the fragment in declares nothing anew.
    public static func usedBindings(for xml: String, in scope: [String: String]) -> [String: String] {
        namespaceBindings(for: xml).merging(scope) { _, own in own }.filter { prefix, _ in
            !prefix.isEmpty && (xml.contains("<\(prefix):") || xml.contains(" \(prefix):") || xml.contains("</\(prefix):"))
        }
    }

    /// The standard prefixes, and a stand-in binding for every other prefix the fragment uses.
    public static func namespaceBindings(for xml: String) -> [String: String] {
        var result = OOXML.standardNamespaces
        let pattern = #/[<\s\/]([A-Za-z_][\w.\-]*):[A-Za-z_]/#
        for match in xml.matches(of: pattern) {
            let prefix = String(match.output.1)
            guard prefix != "xml", prefix != "xmlns", result[prefix] == nil else { continue }
            result[prefix] = "urn:libretto:prefix:\(prefix)"
        }
        return result
    }

    public static func removingSectionBreak(fromPPr xml: String) -> String? {
        editing(xml) { pPr in
            pPr.children(named: "sectPr").forEach(pPr.removeChild)
        }
    }

    public static func removingParagraphIDs(fromAttributes attributes: String) -> String {
        attributes.replacing(#/\s[\w]+:(paraId|textId)="[^"]*"/#, with: "")
    }

    // MARK: - Paragraph properties

    public static let paragraphPropertyOrder = [
        "pStyle", "keepNext", "keepLines", "pageBreakBefore", "framePr", "widowControl", "numPr",
        "suppressLineNumbers", "pBdr", "shd", "tabs", "suppressAutoHyphens", "kinsoku", "wordWrap",
        "overflowPunct", "topLinePunct", "autoSpaceDE", "autoSpaceDN", "bidi", "adjustRightInd", "snapToGrid",
        "spacing", "ind", "contextualSpacing", "mirrorIndents", "suppressOverlap", "jc", "textDirection",
        "textAlignment", "textboxTightWrap", "outlineLvl", "divId", "cnfStyle", "rPr", "sectPr", "pPrChange",
    ]

    /// The `w:pPr` to write for a paragraph, or `nil` if it needs none.
    /// `markRevisionAttributes` are the attributes the mark's tracked change is written with.
    public static func paragraphPropertiesXML(for paragraph: Paragraph, markRevisionAttributes: String? = nil) -> String? {
        let new = paragraph.properties
        let old = paragraph.originalProperties ?? ParagraphProperties()
        let markChanged = paragraph.markRevision != paragraph.originalMarkRevision
        let keptSection = paragraph.preservedPropertiesXML?.contains("sectPr") ?? false
        // A section changed, made here, or taken away.
        let sectionChanged = paragraph.section.map { $0.isChanged || !keptSection } ?? keptSection
        if let preserved = paragraph.preservedPropertiesXML, new == old, !markChanged, !sectionChanged { return preserved }
        if paragraph.preservedPropertiesXML == nil, new == ParagraphProperties(), paragraph.markRevision == nil,
           paragraph.section == nil {
            return nil
        }

        let edited = editing(paragraph.preservedPropertiesXML ?? "<w:pPr/>") { pPr in
            if sectionChanged {
                pPr.children(named: "sectPr").forEach(pPr.removeChild)
                if let section = paragraph.section {
                    let xml = sectionPropertiesXML(for: section)
                    if let element = XMLLite.fragment(xml, namespaces: namespaceBindings(for: xml)) {
                        pPr.insertChild(element, at: pPr.children.count)
                    }
                }
            }
            if markChanged {
                let rPr = child("rPr", of: pPr)
                rPr.children.filter { Revision.Kind(rawValue: $0.name) != nil }.forEach(rPr.removeChild)
                if let revision = paragraph.markRevision,
                   let element = XMLLite.fragment(
                       "<w:\(revision.kind.rawValue)\(markRevisionAttributes ?? revision.attributesXML)/>",
                       namespaces: namespaceBindings(for: revision.attributesXML)
                   ) {
                    // A mark's own changes come before its formatting.
                    rPr.insertChild(element, at: 0)
                }
                if rPr.children.isEmpty { pPr.removeChild(rPr) }
            }
            func set(_ name: String, _ attributes: [String: String]?) {
                pPr.children(named: name).forEach(pPr.removeChild)
                if let attributes { pPr.insertChild(.word(name, attributes), at: pPr.children.count) }
            }
            if new.styleID != old.styleID { set("pStyle", new.styleID.map { ["val": $0] }) }
            if new.alignment != old.alignment { set("jc", new.alignment.map { ["val": $0.rawValue] }) }
            if new.pageBreakBefore != old.pageBreakBefore {
                set("pageBreakBefore", new.pageBreakBefore.map { $0 ? [:] : ["val": "0"] })
            }
            if new.outlineLevel != old.outlineLevel { set("outlineLvl", new.outlineLevel.map { ["val": String($0)] }) }
            func flag(_ value: Bool?) -> [String: String]? { value.map { $0 ? [:] : ["val": "0"] } }
            if new.keepNext != old.keepNext { set("keepNext", flag(new.keepNext)) }
            if new.keepLines != old.keepLines { set("keepLines", flag(new.keepLines)) }
            if new.spaceLatin != old.spaceLatin { set("autoSpaceDE", flag(new.spaceLatin)) }
            if new.spaceDigits != old.spaceDigits { set("autoSpaceDN", flag(new.spaceDigits)) }
            if new.widowControl != old.widowControl { set("widowControl", flag(new.widowControl)) }
            if new.contextualSpacing != old.contextualSpacing { set("contextualSpacing", flag(new.contextualSpacing)) }
            if new.mirrorsIndents != old.mirrorsIndents { set("mirrorIndents", flag(new.mirrorsIndents)) }
            if new.suppressesLineNumbers != old.suppressesLineNumbers {
                set("suppressLineNumbers", flag(new.suppressesLineNumbers))
            }
            if new.shadingHex != old.shadingHex || new.shadingPattern != old.shadingPattern {
                set("shd", new.shadingHex.map { ["val": "clear", "color": "auto", "fill": $0] })
            }
            if new.borders != old.borders {
                pPr.children(named: "pBdr").forEach(pPr.removeChild)
                if let borders = new.borders, !borders.isEmpty {
                    let pBdr = XMLElement.word("pBdr")
                    pPr.insertChild(pBdr, at: pPr.children.count)
                    for (name, line) in [("top", borders.top), ("left", borders.left), ("bottom", borders.bottom),
                                         ("right", borders.right), ("between", borders.between)] {
                        guard let line else { continue }
                        pBdr.insertChild(.word(name, [
                            "val": line.style, "sz": String(line.size), "space": String(line.space),
                            "color": line.colorHex ?? "auto",
                        ]), at: pBdr.children.count)
                    }
                }
            }
            if new.tabStops != old.tabStops {
                pPr.children(named: "tabs").forEach(pPr.removeChild)
                if let stops = new.tabStops, !stops.isEmpty {
                    let tabs = XMLElement.word("tabs")
                    pPr.insertChild(tabs, at: pPr.children.count)
                    for stop in stops {
                        var attributes = ["val": stop.alignment.rawValue, "pos": String(stop.position)]
                        if let leader = stop.leader { attributes["leader"] = leader }
                        tabs.insertChild(.word("tab", attributes), at: tabs.children.count)
                    }
                }
            }
            if new.dropCap != old.dropCap {
                pPr.children(named: "framePr").forEach(pPr.removeChild)
                if let dropCap = new.dropCap {
                    set("framePr", [
                        "dropCap": dropCap.inMargin ? "margin" : "drop", "lines": String(dropCap.lines),
                        "wrap": "around", "vAnchor": "text", "hAnchor": dropCap.inMargin ? "page" : "text",
                    ])
                }
            }
            if new.list != old.list {
                pPr.children(named: "numPr").forEach(pPr.removeChild)
                if let list = new.list {
                    let numPr = XMLElement.word("numPr")
                    pPr.insertChild(numPr, at: pPr.children.count)
                    numPr.insertChild(.word("ilvl", ["val": String(list.level)]), at: 0)
                    numPr.insertChild(.word("numId", ["val": String(list.numberingID)]), at: 1)
                }
            }
            let beforeChanged = new.spacingBefore != old.spacingBefore || new.automaticBefore != old.automaticBefore
            let afterChanged = new.spacingAfter != old.spacingAfter || new.automaticAfter != old.automaticAfter
            if beforeChanged || afterChanged
                || new.lineSpacing != old.lineSpacing {
                let spacing = child("spacing", of: pPr)
                if beforeChanged {
                    spacing.setWordAttribute("before", new.spacingBefore.map(String.init))
                    spacing.setWordAttribute("beforeAutospacing", new.automaticBefore.map { $0 ? "1" : "0" })
                    spacing.setWordAttribute("beforeLines", nil)
                }
                if afterChanged {
                    spacing.setWordAttribute("after", new.spacingAfter.map(String.init))
                    spacing.setWordAttribute("afterAutospacing", new.automaticAfter.map { $0 ? "1" : "0" })
                    spacing.setWordAttribute("afterLines", nil)
                }
                if new.lineSpacing != old.lineSpacing {
                    spacing.setWordAttribute("line", new.lineSpacing.map { String($0.line) })
                    spacing.setWordAttribute("lineRule", new.lineSpacing?.rule.rawValue)
                }
                if spacing.attributes.isEmpty { pPr.removeChild(spacing) }
            }
            if new.indentLeft != old.indentLeft || new.indentRight != old.indentRight
                || new.indentFirstLine != old.indentFirstLine {
                let ind = child("ind", of: pPr)
                if new.indentLeft != old.indentLeft {
                    for name in ["start", "leftChars", "startChars"] { ind.setWordAttribute(name, nil) }
                    ind.setWordAttribute("left", new.indentLeft.map(String.init))
                }
                if new.indentRight != old.indentRight {
                    for name in ["end", "rightChars", "endChars"] { ind.setWordAttribute(name, nil) }
                    ind.setWordAttribute("right", new.indentRight.map(String.init))
                }
                if new.indentFirstLine != old.indentFirstLine {
                    let first = new.indentFirstLine ?? 0
                    for name in ["firstLineChars", "hangingChars"] { ind.setWordAttribute(name, nil) }
                    ind.setWordAttribute("firstLine", new.indentFirstLine != nil && first >= 0 ? String(first) : nil)
                    ind.setWordAttribute("hanging", first < 0 ? String(-first) : nil)
                }
                if ind.attributes.isEmpty { pPr.removeChild(ind) }
            }
            pPr.sortChildren(by: paragraphPropertyOrder)
        }
        guard let edited, edited != "<w:pPr/>" else { return nil }
        return edited
    }

    // MARK: - Run properties

    public static let runPropertyOrder = [
        "rStyle", "rFonts", "b", "bCs", "i", "iCs", "caps", "smallCaps", "strike", "dstrike", "outline", "shadow",
        "emboss", "imprint", "noProof", "snapToGrid", "vanish", "webHidden", "color", "spacing", "w", "kern",
        "position", "sz", "szCs", "highlight", "u", "effect", "bdr", "shd", "fitText", "vertAlign", "rtl", "cs",
        "em", "lang", "eastAsianLayout", "specVanish", "oMath",
    ]

    public static func runPropertiesXML(for format: RunFormat) -> String? {
        let new = format.style
        let old = format.original ?? RunStyle()
        if let preserved = format.preservedPropertiesXML, new == old { return preserved }
        if format.preservedPropertiesXML == nil, new == RunStyle() { return nil }

        let edited = editing(format.preservedPropertiesXML ?? "<w:rPr/>") { rPr in
            func set(_ names: [String], _ attributes: [String: String]?) {
                for name in names {
                    rPr.children(named: name).forEach(rPr.removeChild)
                    if let attributes { rPr.insertChild(.word(name, attributes), at: rPr.children.count) }
                }
            }
            func toggle(_ value: Bool?) -> [String: String]? {
                value.map { $0 ? [:] : ["val": "0"] }
            }
            if new.characterStyleID != old.characterStyleID {
                set(["rStyle"], new.characterStyleID.map { ["val": $0] })
            }
            let fonts: [(String?, String?, [String], [String], String)] = [
                (new.fontName, old.fontName, ["ascii", "hAnsi"], ["asciiTheme", "hAnsiTheme"], "HAnsi"),
                (new.eastAsianFontName, old.eastAsianFontName, ["eastAsia"], ["eastAsiaTheme"], "EastAsia"),
                (new.complexScriptFontName, old.complexScriptFontName, ["cs"], ["cstheme"], "Bidi"),
            ]
            if fonts.contains(where: { $0.0 != $0.1 }) {
                // Each script's font in its own slot, leaving the others as they were.
                let element = rPr.firstChild(named: "rFonts") ?? {
                    let made = XMLElement.word("rFonts")
                    rPr.insertChild(made, at: rPr.children.count)
                    return made
                }()
                for (name, previous, slots, themes, role) in fonts where name != previous {
                    let theme = name == RunStyle.majorThemeFont ? "major" + role
                        : name == RunStyle.minorThemeFont ? "minor" + role : nil
                    for slot in slots { element.setWordAttribute(slot, theme == nil ? name : nil) }
                    if role == "Bidi" { element.setWordAttribute("csTheme", nil) }
                    for slot in themes { element.setWordAttribute(slot, theme) }
                }
                if element.attributes.isEmpty { rPr.removeChild(element) }
            }
            if new.isBold != old.isBold { set(["b"], toggle(new.isBold)) }
            if new.complexScriptBold != old.complexScriptBold || new.isBold != old.isBold {
                set(["bCs"], toggle((new.complexScriptBold ?? new.isBold)))
            }
            if new.isItalic != old.isItalic { set(["i"], toggle(new.isItalic)) }
            if new.complexScriptItalic != old.complexScriptItalic || new.isItalic != old.isItalic {
                set(["iCs"], toggle((new.complexScriptItalic ?? new.isItalic)))
            }
            if new.isStruckThrough != old.isStruckThrough { set(["strike"], toggle(new.isStruckThrough)) }
            if new.allCaps != old.allCaps { set(["caps"], toggle(new.allCaps)) }
            if new.isHidden != old.isHidden { set(["vanish"], toggle(new.isHidden)) }
            if new.underline != old.underline || new.underlineStyle != old.underlineStyle || new.underlineColorHex != old.underlineColorHex {
                if let enabled = new.underline {
                    let line = rPr.firstChild(named: "u") ?? XMLElement.word("u")
                    if line.parent == nil { rPr.insertChild(line, at: rPr.children.count) }
                    line.setWordAttribute("val", enabled ? new.underlineStyle ?? "single" : "none")
                    if new.underlineColorHex != old.underlineColorHex {
                        for name in ["themeColor", "themeTint", "themeShade"] { line.setWordAttribute(name, nil) }
                        line.setWordAttribute("color", new.underlineColorHex)
                    }
                } else {
                    set(["u"], nil)
                }
            }
            if new.isDoubleStruckThrough != old.isDoubleStruckThrough { set(["dstrike"], toggle(new.isDoubleStruckThrough)) }
            if new.smallCaps != old.smallCaps { set(["smallCaps"], toggle(new.smallCaps)) }
            if new.outline != old.outline { set(["outline"], toggle(new.outline)) }
            if new.shadow != old.shadow { set(["shadow"], toggle(new.shadow)) }
            if new.emboss != old.emboss { set(["emboss"], toggle(new.emboss)) }
            if new.imprint != old.imprint { set(["imprint"], toggle(new.imprint)) }
            if new.characterSpacing != old.characterSpacing {
                set(["spacing"], new.characterSpacing.map { ["val": String($0)] })
            }
            if new.position != old.position { set(["position"], new.position.map { ["val": String($0)] }) }
            if new.colorHex != old.colorHex {
                set(["color"], new.colorHex.map { ["val": $0] })
                rPr.children(named: "textFill").forEach(rPr.removeChild)
            }
            if new.fontSize != old.fontSize { set(["sz"], new.fontSize.map { ["val": String($0)] }) }
            if new.complexScriptSize != old.complexScriptSize || new.fontSize != old.fontSize {
                set(["szCs"], (new.complexScriptSize ?? new.fontSize).map { ["val": String($0)] })
            }
            if new.highlight != old.highlight { set(["highlight"], new.highlight.map { ["val": $0] }) }
            if new.verticalAlignment != old.verticalAlignment {
                set(["vertAlign"], new.verticalAlignment.map { ["val": $0.rawValue] })
            }
            rPr.sortChildren(by: runPropertyOrder)
        }
        guard let edited, edited != "<w:rPr/>" else { return nil }
        return edited
    }

    // MARK: - Section properties

    public static let sectionPropertyOrder = [
        "headerReference", "footerReference", "footnotePr", "endnotePr", "type", "pgSz", "pgMar", "paperSrc",
        "pgBorders", "lnNumType", "pgNumType", "cols", "formProt", "vAlign", "noEndnote", "titlePg",
        "textDirection", "bidi", "rtlGutter", "docGrid", "printerSettings", "sectPrChange",
    ]

    public static func sectionPropertiesXML(for setup: PageSetup) -> String {
        let base = setup.preservedXML ?? """
            <w:sectPr><w:pgSz/><w:pgMar w:header="708" w:footer="708" w:gutter="0"/>\
            <w:cols w:space="708"/><w:docGrid w:linePitch="360"/></w:sectPr>
            """
        let referencesChanged = setup.headerFooters != (setup.originalHeaderFooters ?? HeaderFooterReferences())
        if setup.preservedXML != nil, setup.original == setup.values, !referencesChanged { return base }
        return editing(base) { sectPr in
            if referencesChanged {
                sectPr.children.filter { $0.name == "headerReference" || $0.name == "footerReference" }
                    .forEach(sectPr.removeChild)
                for (name, references) in [("headerReference", setup.headerFooters.headers),
                                           ("footerReference", setup.headerFooters.footers)] {
                    for kind in HeaderFooterKind.allCases {
                        guard let id = references[kind] else { continue }
                        let reference = XMLElement(
                            name: name, qualifiedName: "w:" + name, attributes: ["type": kind.rawValue, "id": id],
                            qualifiedAttributes: ["w:type": kind.rawValue, "r:id": id]
                        )
                        sectPr.insertChild(reference, at: sectPr.children.count)
                    }
                }
                sectPr.children(named: "titlePg").forEach(sectPr.removeChild)
                if setup.headerFooters.titlePage { sectPr.insertChild(.word("titlePg"), at: sectPr.children.count) }
            }
            guard setup.preservedXML == nil || setup.original != setup.values else {
                sectPr.sortChildren(by: sectionPropertyOrder)
                return
            }
            sectPr.children(named: "type").forEach(sectPr.removeChild)
            if setup.start != .nextPage { sectPr.insertChild(.word("type", ["val": setup.start.rawValue]), at: sectPr.children.count) }
            let columns = child("cols", of: sectPr)
            columns.setWordAttribute("num", setup.columns > 1 ? String(setup.columns) : nil)
            columns.setWordAttribute("space", String(setup.columnSpacing))
            if setup.columnSizes.isEmpty, setup.original?.columnSizes.isEmpty == false {
                columns.setWordAttribute("equalWidth", nil)
                columns.children(named: "col").forEach(columns.removeChild)
            }
            let numbers = setup.pageNumberFormat != nil || setup.pageNumberStart != nil
            if let numbering = sectPr.firstChild(named: "pgNumType") ?? (numbers ? child("pgNumType", of: sectPr) : nil) {
                numbering.setWordAttribute("fmt", setup.pageNumberFormat)
                numbering.setWordAttribute("start", setup.pageNumberStart.map(String.init))
                if numbering.attributes.isEmpty { sectPr.removeChild(numbering) }
            }
            if (setup.original?.textDirection ?? .horizontal) != setup.textDirection {
                sectPr.children(named: "textDirection").forEach(sectPr.removeChild)
                if setup.textDirection != .horizontal {
                    sectPr.insertChild(.word("textDirection", ["val": setup.textDirection.rawValue]), at: sectPr.children.count)
                }
            }
            if setup.original?.rightToLeft != setup.rightToLeft {
                sectPr.children(named: "bidi").forEach(sectPr.removeChild)
                if setup.rightToLeft { sectPr.insertChild(.word("bidi"), at: sectPr.children.count) }
            }
            if setup.original?.verticalAlignment != setup.verticalAlignment {
                sectPr.children(named: "vAlign").forEach(sectPr.removeChild)
                if setup.verticalAlignment != .top {
                    sectPr.insertChild(.word("vAlign", ["val": setup.verticalAlignment.rawValue]), at: sectPr.children.count)
                }
            }
            let size = child("pgSz", of: sectPr)
            size.setWordAttribute("w", String(setup.width))
            size.setWordAttribute("h", String(setup.height))
            size.setWordAttribute("orient", setup.isLandscape ? "landscape" : nil)
            let margins = child("pgMar", of: sectPr)
            margins.setWordAttribute("top", String(setup.marginTop))
            margins.setWordAttribute("bottom", String(setup.marginBottom))
            margins.setWordAttribute("start", nil)
            margins.setWordAttribute("end", nil)
            margins.setWordAttribute("left", String(setup.marginLeft))
            margins.setWordAttribute("right", String(setup.marginRight))
            margins.setWordAttribute("gutter", String(setup.gutter))
            for (name, value) in [("header", setup.headerDistance), ("footer", setup.footerDistance)]
            where margins.attribute(name) == nil {
                margins.setWordAttribute(name, String(value))
            }
            sectPr.sortChildren(by: sectionPropertyOrder)
        } ?? base
    }

    /// `w:style`'s children, in schema order.
    public static let styleOrder = [
        "name", "aliases", "basedOn", "next", "link", "autoRedefine", "hidden", "uiPriority", "semiHidden",
        "unhideWhenUsed", "qFormat", "locked", "personal", "personalCompose", "personalReply", "rsid", "pPr", "rPr",
        "tblPr", "trPr", "tcPr", "tblStylePr",
    ]

    // MARK: - Settings

    /// `w:settings`'s children, in schema order.
    public static let settingsOrder = [
        "writeProtection", "view", "zoom", "removePersonalInformation", "removeDateAndTime",
        "doNotDisplayPageBoundaries", "displayBackgroundShape", "printPostScriptOverText",
        "printFractionalCharacterWidth", "printFormsData", "embedTrueTypeFonts", "embedSystemFonts",
        "saveSubsetFonts", "saveFormsData", "mirrorMargins", "alignBordersAndEdges", "bordersDoNotSurroundHeader",
        "bordersDoNotSurroundFooter", "gutterAtTop", "hideSpellingErrors", "hideGrammaticalErrors",
        "activeWritingStyle", "proofState", "formsDesign", "attachedTemplate", "linkStyles", "stylePaneFormatFilter",
        "stylePaneSortMethod", "documentType", "mailMerge", "revisionView", "trackRevisions", "doNotTrackMoves",
        "doNotTrackFormatting", "documentProtection", "autoFormatOverride", "styleLockTheme", "styleLockQFSet",
        "defaultTabStop", "autoHyphenation", "consecutiveHyphenLimit", "hyphenationZone", "doNotHyphenateCaps",
        "showEnvelope", "summaryLength", "clickAndTypeStyle", "defaultTableStyle", "evenAndOddHeaders",
        "bookFoldRevPrinting", "bookFoldPrinting", "bookFoldPrintingSheets", "drawingGridHorizontalSpacing",
        "drawingGridVerticalSpacing", "displayHorizontalDrawingGridEvery", "displayVerticalDrawingGridEvery",
        "doNotUseMarginsForDrawingGridOrigin", "drawingGridHorizontalOrigin", "drawingGridVerticalOrigin",
        "doNotShadeFormData", "noPunctuationKerning", "characterSpacingControl", "printTwoOnOne",
        "strictFirstAndLastChars", "noLineBreaksAfter", "noLineBreaksBefore", "savePreviewPicture",
        "doNotValidateAgainstSchema", "saveInvalidXml", "ignoreMixedContent", "alwaysShowPlaceholderText",
        "doNotDemarcateInvalidXml", "saveXmlDataOnly", "useXSLTWhenSaving", "saveThroughXslt", "showXMLTags",
        "alwaysMergeEmptyNamespace", "updateFields", "hdrShapeDefaults", "footnotePr", "endnotePr", "compat",
        "docVars", "rsids", "mathPr", "attachedSchema", "themeFontLang", "clrSchemeMapping",
        "doNotIncludeSubdocsInStats", "doNotAutoCompressPictures", "forceUpgrade", "captions",
        "readModeInkLockDown", "smartTagType", "schemaLibrary", "shapeDefaults", "doNotEmbedSmartTags",
        "decimalSymbol", "listSeparator",
    ]

    // MARK: - Helpers

    /// The first child of that name, created at the end if there is none.
    private static func child(_ name: String, of parent: XMLElement) -> XMLElement {
        if let existing = parent.firstChild(named: name) { return existing }
        let created = XMLElement.word(name)
        parent.insertChild(created, at: parent.children.count)
        return created
    }
}
