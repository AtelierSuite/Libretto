import Foundation

/// The document's style definitions, from `word/styles.xml`.
public struct StyleSheet: Equatable, Sendable {
    public var styles: [String: Style] = [:]
    public struct FontInfo: Equatable, Sendable {
        public let alternate: String?
        public let family: String?
        public let fixedPitch: Bool

        public var fallback: String? {
            if fixedPitch || family == "modern" { return "Courier New" }
            switch family {
            case "roman": return "Times New Roman"
            case "swiss": return "Arial"
            default: return nil
            }
        }
    }

    public struct MathDefaults: Hashable, Sendable {
        var alignment: String?
        var useParagraphAlignment = false
        var integralLimits: String?
        var otherLimits: String?
        var smallFractions = false
        var breakMode: String?
        var subtraction: String?
        var wrapIndent: Int?
        var wrapRight = false

        public init() {}

        init(_ settings: XMLElement) {
            func value(_ key: String) -> String? { settings.firstChild(named: key)?.attribute("val") }
            func limits(_ key: String) -> String? {
                guard let raw = value(key), raw == "undOvr" || raw == "subSup" else { return nil }
                return raw
            }
            if let mode = value("brkBin"), ["after", "repeat"].contains(mode) { breakMode = mode }
            if let signs = value("brkBinSub"), ["+-", "-+"].contains(signs) { subtraction = signs }
            wrapRight = PropertyReader.isOn(settings.firstChild(named: "wrapRight")) == true
            if !wrapRight, let indent = value("wrapIndent").flatMap(Int.init), (0...31680).contains(indent) {
                wrapIndent = indent
            }
            useParagraphAlignment = PropertyReader.isOn(settings.firstChild(named: "dispDef")) == false
            if let jc = value("defJc"), ["left", "right", "center", "centerGroup"].contains(jc) { alignment = jc }
            integralLimits = limits("intLim")
            otherLimits = limits("naryLim")
            smallFractions = PropertyReader.isOn(settings.firstChild(named: "smallFrac")) == true
        }

        public func resolving(_ paragraph: ParagraphProperties) -> Self {
            guard useParagraphAlignment else { return self }
            var result = self
            let rtl = paragraph.rightToLeft == true
            switch paragraph.alignment ?? .leading {
            case .center: result.alignment = "center"
            case .trailing: result.alignment = rtl ? "left" : "right"
            default: result.alignment = rtl ? "right" : "left"
            }
            return result
        }

        public func applyToDisplayTree(_ root: XMLElement) {
            guard root.name == "oMathPara" else { return }
            func supply(_ node: XMLElement, _ key: String, _ value: String?) {
                guard let value else { return }
                let name = node.name + "Pr"
                let properties = node.firstChild(named: name) ?? XMLElement(name: name, attributes: [:])
                guard properties.firstChild(named: key) == nil else { return }
                if properties.parent == nil { node.insertChild(properties, at: 0) }
                properties.insertChild(XMLElement(name: key, attributes: ["val": value]), at: 0)
            }
            supply(root, "jc", alignment)
            supply(root, "brkBin", breakMode)
            if breakMode == "repeat" { supply(root, "brkBinSub", subtraction) }
            if wrapRight { supply(root, "wrapRight", "1") }
            if let wrapIndent { supply(root, "wrapIndent", String(wrapIndent)) }
            guard integralLimits != nil || otherLimits != nil || smallFractions else { return }
            var pending = root.children
            while let node = pending.popLast() {
                if node.name == "nary" {
                    let symbol = node.firstDescendant(atPath: "naryPr/chr")?.attribute("val") ?? "∫"
                    let integral = ("∫"..."∳").contains(symbol) || symbol == "⨌"
                    supply(node, "limLoc", integral ? integralLimits : otherLimits)
                } else if node.name == "f" && smallFractions {
                    supply(node, "smallFrac", "1")
                }
                pending += node.children
            }
        }
    }

    public var mathDefaults = MathDefaults()
    public var fonts: [String: FontInfo] = [:]
    public var themeColors: [String: String] = [:]
    public var collapsesParagraphSpacing = true
    public var fixedAutomaticSpacing = false
    public var autoHyphenation = false
    public var hyphenationZone: Int?
    public var consecutiveHyphenLimit: Int?
    public var doNotHyphenateCaps = false
    public var defaultParagraphProperties = ParagraphProperties()
    public var defaultRunStyle = RunStyle()
    /// The paragraph style a paragraph with no `w:pStyle` uses, usually "Normal".
    public var defaultParagraphStyleID: String?
    public var defaultCharacterStyleID: String?
    /// The body and heading fonts the theme names, which runs refer to by role.
    public var minorFont: String?
    public var majorFont: String?
    /// The theme's fonts for East Asian and complex script text, where it names any.
    public var minorEastAsianFont: String?
    public var majorEastAsianFont: String?
    public var minorComplexScriptFont: String?
    public var majorComplexScriptFont: String?
    /// Built-in styles Libretto added because the document used one it did
    /// not define, to be written into the styles part on save.
    public var added: [ParagraphStyleChoice] = []
    public var addedTableStyles: [BuiltInTableStyle] = []

    public struct Style: Equatable, Sendable {
        public var id: String
        public var name: String
        public var kind: Kind
        public var basedOn: String?
        public var next: String?
        public var paragraphProperties = ParagraphProperties()
        public var runStyle = RunStyle()
        /// Whether the table style draws borders.
        public var hasTableBorders = false
        /// Six-digit RGB of the table style's borders.
        public var tableBorderColorHex: String?
        /// A table style's lines and cell margins for the whole table.
        public var tableBorders: TableBorders?
        public var tableRightToLeft: Bool?
        public var tableCellMargins: CellMargins?
        /// A table style's formatting for parts of the table, by `w:tblStylePr`
        /// type, with what the style says of the whole table as `wholeTable`.
        public var tableConditions: [TableCondition.Kind: TableCondition] = [:]
        /// `w:qFormat`: offered among the quick styles. `w:semiHidden`: not offered at all.
        public var isQuick = false
        public var isHidden = false
        /// The style's properties as read, and their elements, so a changed
        /// style has only what changed patched. `nil` for a style made in Libretto.
        public var originalParagraphProperties: ParagraphProperties?
        public var originalRunStyle: RunStyle?
        public var paragraphPropertiesXML: String?
        public var runPropertiesXML: String?
        /// Made in Libretto, to be added to the styles part on save.
        public var isCreated = false

        /// Whether it differs from the definition it was read with.
        public var isModified: Bool {
            !isCreated && (paragraphProperties != (originalParagraphProperties ?? ParagraphProperties())
                || runStyle != (originalRunStyle ?? RunStyle()))
        }

        public enum Kind: String, Sendable {
            case paragraph, character, table, numbering
        }

        public init(
            id: String,
            name: String,
            kind: Kind,
            basedOn: String? = nil,
            next: String? = nil,
            paragraphProperties: ParagraphProperties = ParagraphProperties(),
            runStyle: RunStyle = RunStyle(),
            hasTableBorders: Bool = false,
            tableBorderColorHex: String? = nil,
            tableConditions: [TableCondition.Kind: TableCondition] = [:],
            isQuick: Bool = false,
            isHidden: Bool = false,
            originalParagraphProperties: ParagraphProperties? = nil,
            originalRunStyle: RunStyle? = nil,
            paragraphPropertiesXML: String? = nil,
            runPropertiesXML: String? = nil,
            isCreated: Bool = false
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.basedOn = basedOn
            self.next = next
            self.paragraphProperties = paragraphProperties
            self.runStyle = runStyle
            self.hasTableBorders = hasTableBorders
            self.tableBorderColorHex = tableBorderColorHex
            self.tableConditions = tableConditions
            self.isQuick = isQuick
            self.isHidden = isHidden
            self.originalParagraphProperties = originalParagraphProperties
            self.originalRunStyle = originalRunStyle
            self.paragraphPropertiesXML = paragraphPropertiesXML
            self.runPropertiesXML = runPropertiesXML
            self.isCreated = isCreated
        }
    }

    // MARK: - Resolution

    /// Paragraph properties a paragraph ends up with: document defaults, then
    /// its style and everything that style is based on, then its own.
    public func resolvedParagraphProperties(_ direct: ParagraphProperties) -> ParagraphProperties {
        var result = defaultParagraphProperties
        for style in chain(from: direct.styleID ?? defaultParagraphStyleID) {
            result = result.merged(with: style.paragraphProperties)
        }
        result = result.merged(with: direct)
        if result.automaticBefore == true { result.spacingBefore = fixedAutomaticSpacing ? 100 : 280 }
        if result.automaticAfter == true { result.spacingAfter = fixedAutomaticSpacing ? 200 : 280 }
        return result
    }

    public func paragraphSpacing(
        _ properties: ParagraphProperties, in blocks: [Block], at index: Int
    ) -> (before: Int, after: Int) {
        func paragraph(_ i: Int) -> Paragraph? {
            guard blocks.indices.contains(i), case .paragraph(let p) = blocks[i] else { return nil }
            return p
        }
        return paragraphSpacing(properties, previous: paragraph(index - 1), next: paragraph(index + 1))
    }

    func paragraphSpacing(
        _ properties: ParagraphProperties, previous: Paragraph?, next: Paragraph?
    ) -> (before: Int, after: Int) {
        func matches(_ paragraph: Paragraph?) -> Bool {
            guard let paragraph else { return false }
            return (paragraph.properties.styleID ?? defaultParagraphStyleID) == (properties.styleID ?? defaultParagraphStyleID)
        }
        let contextual = properties.contextualSpacing == true
        let after = contextual && matches(next) ? 0 : properties.spacingAfter ?? 0
        let before = contextual && matches(previous) ? 0 : properties.spacingBefore ?? 0
        guard collapsesParagraphSpacing, before > 0, properties.pageBreakBefore != true,
              let previous, previous.section == nil else { return (before, after) }
        switch previous.inlines.last?.content {
        case .pageBreak, .columnBreak: return (before, after)
        default: break
        }
        let preceding = resolvedParagraphProperties(previous.properties)
        let gap = preceding.contextualSpacing == true && matches(previous) ? 0 : preceding.spacingAfter ?? 0
        return (max(0, before - max(0, gap)), after)
    }

    /// Character formatting a run ends up with, in the same order Word
    /// applies it: defaults, paragraph style, character style, direct.
    public func resolvedRunStyle(_ direct: RunStyle, paragraphStyleID: String?) -> RunStyle {
        var result = defaultRunStyle
        for style in chain(from: paragraphStyleID ?? defaultParagraphStyleID) {
            result = result.merged(with: style.runStyle)
        }
        for style in chain(from: direct.characterStyleID ?? defaultCharacterStyleID) {
            result = result.merged(with: style.runStyle)
        }
        var own = direct
        own.characterStyleID = nil
        return result.merged(with: own)
    }

    /// A style and its ancestors, root first.
    private func chain(from id: String?) -> [Style] {
        var result: [Style] = []
        var seen: Set<String> = []
        var current = id
        while let key = current, !seen.contains(key), let style = styles[key] {
            seen.insert(key)
            result.insert(style, at: 0)
            current = style.basedOn
        }
        return result
    }

    public func tableRightToLeft(styleID: String?) -> Bool {
        chain(from: styleID).compactMap(\.tableRightToLeft).last ?? false
    }

    public func tableHasBorders(styleID: String?) -> Bool {
        chain(from: styleID).contains { $0.hasTableBorders }
    }

    /// A table style's lines and cell margins, with what it inherits from the styles it is based on.
    public func tableBorders(styleID: String?) -> TableBorders? {
        chain(from: styleID).compactMap(\.tableBorders).reduce(nil) { ($0 ?? TableBorders()).merged(with: $1) }
    }

    public func tableCellMargins(styleID: String?) -> CellMargins? {
        chain(from: styleID).compactMap(\.tableCellMargins).reduce(nil) { ($0 ?? CellMargins()).merged(with: $1) }
    }

    public func tableBorderColor(styleID: String?) -> String? {
        chain(from: styleID).reversed().lazy.compactMap(\.tableBorderColorHex).first
    }

    /// A table style's conditional formatting, with what a style inherits
    /// from the one it is based on.
    public func tableConditions(styleID: String?) -> [TableCondition.Kind: TableCondition] {
        var result: [TableCondition.Kind: TableCondition] = [:]
        for style in chain(from: styleID) {
            for (kind, condition) in style.tableConditions {
                result[kind] = result[kind].map { $0.merged(with: condition) } ?? condition
            }
        }
        return result
    }

    // MARK: - Choosing styles

    /// The heading level a paragraph style stands for, if it is a heading.
    public func headingLevel(ofStyle id: String?) -> Int? {
        guard let id else { return nil }
        let resolved = resolvedParagraphProperties(ParagraphProperties(styleID: id))
        if let level = resolved.outlineLevel, level < 9 { return level + 1 }
        let name = (styles[id]?.name ?? id).lowercased()
        guard name.hasPrefix("heading") else { return nil }
        return Int(String(name.dropFirst("heading".count)).trimmed)
    }

    /// The style ID for one of the paragraph styles the style menu offers,
    /// matched by Word's built-in names, which do not change with the language
    /// Word runs in, whatever the file chose to call the IDs.
    public func styleID(for choice: ParagraphStyleChoice) -> String? {
        let wanted = choice.builtInName.lowercased()
        if let match = styles.values.first(where: { $0.kind == .paragraph && $0.name.lowercased() == wanted }) {
            return match.id
        }
        let compact = wanted.replacingOccurrences(of: " ", with: "")
        return styles.values.first { $0.kind == .paragraph && $0.id.lowercased() == compact }?.id
    }

    /// The style ID for a menu choice, adding the built-in definition first
    /// if the document has none.
    public mutating func ensureStyle(_ choice: ParagraphStyleChoice) -> String {
        if let existing = styleID(for: choice) { return existing }
        var id = choice.defaultID
        while styles[id] != nil { id += "1" }
        guard var style = BuiltInStyles.style(for: choice) else { return id }
        style.id = id
        if style.basedOn.map({ styles[$0] == nil }) ?? false {
            style.basedOn = defaultParagraphStyleID
        }
        styles[id] = style
        added.append(choice)
        return id
    }

    /// Paragraph styles to offer: the quick styles, those the document uses,
    /// and those made in Libretto, by name.
    public func offeredParagraphStyles(using used: Set<String>) -> [Style] {
        styles.values.filter { style in
            style.kind == .paragraph && !style.isHidden && (style.isQuick || used.contains(style.id) || style.isCreated)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A new paragraph style, returning its ID: one made from its name, unlike any other.
    public mutating func createParagraphStyle(
        name: String, basedOn: String?, paragraph: ParagraphProperties, run: RunStyle
    ) -> String {
        let stem = name.filter { $0.isLetter || $0.isNumber }
        var id = stem.isEmpty ? "Style" : stem
        var number = 1
        while styles[id] != nil {
            number += 1
            id = (stem.isEmpty ? "Style" : stem) + String(number)
        }
        var properties = paragraph
        properties.styleID = nil
        var runStyle = run
        runStyle.characterStyleID = nil
        var style = Style(id: id, name: name, kind: .paragraph, basedOn: basedOn, next: nil)
        style.paragraphProperties = properties
        style.runStyle = runStyle
        style.isQuick = true
        style.isCreated = true
        styles[id] = style
        return id
    }

    /// Table styles to offer: the document's own, then Word's that it lacks.
    public var tableStyles: [(id: String, name: String)] {
        let own = styles.values.filter { $0.kind == .table && !$0.isHidden && $0.id != defaultTableStyleID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { (id: $0.id, name: $0.name) }
        let names = Set(own.map { $0.name.lowercased() })
        return own + BuiltInTableStyle.allCases.filter { !names.contains($0.name.lowercased()) && styles[$0.rawValue] == nil }
            .map { (id: $0.rawValue, name: $0.name) }
    }

    /// The table style a table without one uses, usually "Normal Table".
    public var defaultTableStyleID: String? {
        styles.values.first { $0.kind == .table && $0.name.lowercased() == "normal table" }?.id
    }

    /// The ID of a table style to put a table in, adding Word's definition first if the document lacks it.
    public mutating func ensureTableStyle(_ id: String) -> String {
        guard styles[id] == nil, let builtIn = BuiltInTableStyle(rawValue: id), var style = builtIn.style else { return id }
        if style.basedOn.map({ styles[$0] == nil }) ?? false { style.basedOn = nil }
        styles[id] = style
        addedTableStyles.append(builtIn)
        return id
    }

    /// A table of contents' style for a heading level, Word's `toc 1` to `toc 9`,
    /// added if the document lacks it: indented by level, its page number at a dotted right tab.
    public mutating func ensureContentsStyle(level: Int, width: Int) -> String {
        let name = "toc \(level)"
        if let existing = styles.values.first(where: { $0.kind == .paragraph && $0.name.lowercased() == name }) {
            return existing.id
        }
        let id = "TOC\(level)"
        var style = Style(id: id, name: name, kind: .paragraph, basedOn: defaultParagraphStyleID, next: defaultParagraphStyleID)
        style.paragraphProperties = ParagraphProperties(
            spacingAfter: 100, indentLeft: (level - 1) * 220,
            tabStops: [TabStop(position: max(1440, width), alignment: .right, leader: "dot")]
        )
        style.isCreated = true
        styles[id] = style
        return id
    }

    /// Which of the menu's styles a paragraph is in.
    public func choice(forStyle id: String?) -> ParagraphStyleChoice? {
        let resolvedID = id ?? defaultParagraphStyleID
        return ParagraphStyleChoice.allCases.first { styleID(for: $0) == resolvedID }
    }

    public init(
        styles: [String: Style] = [:],
        defaultParagraphProperties: ParagraphProperties = ParagraphProperties(),
        defaultRunStyle: RunStyle = RunStyle(),
        defaultParagraphStyleID: String? = nil,
        defaultCharacterStyleID: String? = nil,
        minorFont: String? = nil,
        majorFont: String? = nil,
        added: [ParagraphStyleChoice] = [],
        addedTableStyles: [BuiltInTableStyle] = []
    ) {
        self.styles = styles
        self.defaultParagraphProperties = defaultParagraphProperties
        self.defaultRunStyle = defaultRunStyle
        self.defaultParagraphStyleID = defaultParagraphStyleID
        self.defaultCharacterStyleID = defaultCharacterStyleID
        self.minorFont = minorFont
        self.majorFont = majorFont
        self.added = added
        self.addedTableStyles = addedTableStyles
    }
}

/// The paragraph styles the style menu offers. Every document Word makes can
/// use these, and Libretto adds their definitions to any that lacks one.
public enum ParagraphStyleChoice: String, CaseIterable, Identifiable, Sendable {
    case title
    case subtitle
    case heading1
    case heading2
    case heading3
    case body
    case quote

    public var id: String { rawValue }

    public var builtInName: String {
        switch self {
        case .title: return "Title"
        case .subtitle: return "Subtitle"
        case .heading1: return "heading 1"
        case .heading2: return "heading 2"
        case .heading3: return "heading 3"
        case .body: return "Normal"
        case .quote: return "Quote"
        }
    }

    /// The ID Libretto gives the style when it has to add it.
    public var defaultID: String {
        switch self {
        case .title: return "Title"
        case .subtitle: return "Subtitle"
        case .heading1: return "Heading1"
        case .heading2: return "Heading2"
        case .heading3: return "Heading3"
        case .body: return "Normal"
        case .quote: return "Quote"
        }
    }

    public var label: String {
        switch self {
        case .title: return String(localized: "Style.Title", bundle: .engine)
        case .subtitle: return String(localized: "Style.Subtitle", bundle: .engine)
        case .heading1: return String(localized: "Style.Heading1", bundle: .engine)
        case .heading2: return String(localized: "Style.Heading2", bundle: .engine)
        case .heading3: return String(localized: "Style.Heading3", bundle: .engine)
        case .body: return String(localized: "Style.Body", bundle: .engine)
        case .quote: return String(localized: "Style.Quote", bundle: .engine)
        }
    }
}

// MARK: - Table styles

/// What a table style does to one part of a table: its header row, its
/// banded rows, its first column and so on.
public struct TableCondition: Equatable, Sendable {
    public var shadingPattern: ShapePattern?
    public var runStyle = RunStyle()
    public var paragraphProperties = ParagraphProperties()
    /// Six-digit RGB cell shading.
    public var fillHex: String?
    /// The lines of the cells in this part of the table.
    public var borders: TableBorders?
    public var verticalAlignment: TableCell.VerticalAlignment?

    /// `w:tblStylePr` types, in the order Word applies them, each over the
    /// ones before it.
    public enum Kind: String, CaseIterable, Sendable {
        case wholeTable
        case band1Vert, band2Vert, band1Horz, band2Horz
        case firstCol, lastCol, firstRow, lastRow
        case neCell, nwCell, seCell, swCell
    }

    public func merged(with other: TableCondition) -> TableCondition {
        TableCondition(
            runStyle: runStyle.merged(with: other.runStyle),
            paragraphProperties: paragraphProperties.merged(with: other.paragraphProperties),
            fillHex: other.fillHex ?? fillHex,
            shadingPattern: other.fillHex == nil ? shadingPattern : other.shadingPattern,
            borders: other.borders.map { (borders ?? TableBorders()).merged(with: $0) } ?? borders,
            verticalAlignment: other.verticalAlignment ?? verticalAlignment
        )
    }

    public init(
        runStyle: RunStyle = RunStyle(),
        paragraphProperties: ParagraphProperties = ParagraphProperties(),
        fillHex: String? = nil,
        shadingPattern: ShapePattern? = nil,
        borders: TableBorders? = nil,
        verticalAlignment: TableCell.VerticalAlignment? = nil
    ) {
        self.runStyle = runStyle
        self.paragraphProperties = paragraphProperties
        self.fillHex = fillHex
        self.shadingPattern = shadingPattern
        self.borders = borders
        self.verticalAlignment = verticalAlignment
    }
}

/// Which of its style's conditional formats a table turns on, from `w:tblLook`.
public struct TableLook: Equatable, Sendable {
    public var firstRow = true
    public var lastRow = false
    public var firstColumn = true
    public var lastColumn = false
    public var bandedRows = true
    public var bandedColumns = false

    public init(
        firstRow: Bool = true,
        lastRow: Bool = false,
        firstColumn: Bool = true,
        lastColumn: Bool = false,
        bandedRows: Bool = true,
        bandedColumns: Bool = false
    ) {
        self.firstRow = firstRow
        self.lastRow = lastRow
        self.firstColumn = firstColumn
        self.lastColumn = lastColumn
        self.bandedRows = bandedRows
        self.bandedColumns = bandedColumns
    }
}

// MARK: - Numbering

/// List definitions, from `word/numbering.xml`.
public struct NumberingDefinitions: Equatable, Sendable {
    public var picturePart: String?
    public var pictures: [Int: InlineImage] = [:]

    /// `w:num` instances: numbering ID to the abstract definition it uses.
    public var instances: [Int: Int] = [:]
    public var abstracts: [Int: [Int: ListLevel]] = [:]
    /// Where an instance starts its levels over, from `w:lvlOverride/w:startOverride`:
    /// numbering ID to level to the number it starts at.
    public var overrides: [Int: [Int: Int]] = [:]
    /// Levels an instance defines for itself, from `w:lvlOverride/w:lvl`: numbering ID to level.
    public var levelOverrides: [Int: [Int: ListLevel]] = [:]
    /// Lists Libretto created, to be added to the numbering part on save.
    public var added: [AddedList] = []

    public struct ListLevel: Equatable, Sendable {
        /// `w:lvlJc`: which edge of the marker sits where the first line starts.
        public enum Alignment: String, Sendable { case left, center, right }
        /// `w:suff`: what comes between the marker and the text.
        public enum Suffix: String, Sendable { case tab, space, nothing }

        public var format: String
        /// `%1.` and the like.
        public var text: String
        public var start = 1
        /// Twips.
        public var indentLeft: Int?
        public var hanging: Int?
        /// A first line indented rather than hung, when there is no `hanging`.
        public var firstLine: Int?
        public var alignment = Alignment.left
        public var suffix = Suffix.tab
        /// `w:lvlRestart`: the level, counted from 1, that starts this one over when used;
        /// 0 for never, `nil` for any level above.
        public var restartLevel: Int?
        /// `w:isLgl`: every number in the marker is shown in arabic numerals.
        public var isLegal = false
        /// The marker's own formatting, over the paragraph's.
        public var pictureID: Int?
        public var markerStyle: RunStyle?

        public init(
            format: String, text: String, start: Int = 1, indentLeft: Int? = nil, hanging: Int? = nil,
            firstLine: Int? = nil, alignment: Alignment = .left, suffix: Suffix = .tab, restartLevel: Int? = nil,
            isLegal: Bool = false, markerStyle: RunStyle? = nil
        ) {
            self.format = format
            self.text = text
            self.start = start
            self.indentLeft = indentLeft
            self.hanging = hanging
            self.firstLine = firstLine
            self.alignment = alignment
            self.suffix = suffix
            self.restartLevel = restartLevel
            self.isLegal = isLegal
            self.markerStyle = markerStyle
        }
    }

    public struct AddedList: Equatable, Sendable {
        public var numberingID: Int
        public var abstractID: Int
        public var kind: ListKind
        /// Whether the abstract definition is new too, rather than one this
        /// instance numbers afresh.
        public var isNewDefinition = true

        public init(numberingID: Int, abstractID: Int, kind: ListKind, isNewDefinition: Bool = true) {
            self.numberingID = numberingID
            self.abstractID = abstractID
            self.kind = kind
            self.isNewDefinition = isNewDefinition
        }
    }

    public func level(_ level: Int, of numberingID: Int) -> ListLevel? {
        if let own = levelOverrides[numberingID]?[level] { return own }
        guard let abstract = instances[numberingID] else { return nil }
        return abstracts[abstract]?[level]
    }

    public func kind(of numberingID: Int) -> ListKind? {
        guard let level = level(0, of: numberingID) else { return nil }
        return level.format == "bullet" ? .bulleted : .numbered
    }

    /// A list of `kind` to put paragraphs in: one Libretto already made, or a new one.
    public mutating func numberingID(for kind: ListKind) -> Int {
        if let existing = added.first(where: { $0.kind == kind }) { return existing.numberingID }
        return addList(kind)
    }

    /// A new list of `kind`, numbered from its own start.
    public mutating func addList(_ kind: ListKind) -> Int {
        addList(levels: Self.levels(for: kind), kind: kind)
    }

    /// A new list with its own definition.
    public mutating func addList(levels: [Int: ListLevel], kind: ListKind) -> Int {
        let numberingID = (instances.keys.max() ?? 0) + 1
        let abstractID = (abstracts.keys.max() ?? -1) + 1
        instances[numberingID] = abstractID
        abstracts[abstractID] = levels
        added.append(AddedList(numberingID: numberingID, abstractID: abstractID, kind: kind))
        return numberingID
    }

    /// A new instance of an existing list's definition, starting `level` over at `start`.
    public mutating func restartList(_ numberingID: Int, level: Int, at start: Int) -> Int? {
        guard let abstractID = instances[numberingID], let kind = kind(of: numberingID) else { return nil }
        let restarted = (instances.keys.max() ?? 0) + 1
        instances[restarted] = abstractID
        overrides[restarted] = [level: start]
        added.append(AddedList(numberingID: restarted, abstractID: abstractID, kind: kind, isNewDefinition: false))
        return restarted
    }

    public static func levels(for kind: ListKind) -> [Int: ListLevel] {
        let bullets = ["\u{2022}", "\u{25E6}", "\u{25AA}"]
        let formats = ["decimal", "lowerLetter", "lowerRoman"]
        return Dictionary(uniqueKeysWithValues: (0..<9).map { level in
            let left = 720 * (level + 1)
            switch kind {
            case .bulleted:
                return (level, ListLevel(
                    format: "bullet", text: bullets[level % bullets.count], indentLeft: left, hanging: 360
                ))
            case .numbered:
                return (level, ListLevel(
                    format: formats[level % formats.count], text: "%\(level + 1).", indentLeft: left, hanging: 360
                ))
            }
        })
    }

    public init(
        instances: [Int: Int] = [:],
        abstracts: [Int: [Int: ListLevel]] = [:],
        overrides: [Int: [Int: Int]] = [:],
        levelOverrides: [Int: [Int: ListLevel]] = [:],
        added: [AddedList] = []
    ) {
        self.instances = instances
        self.abstracts = abstracts
        self.overrides = overrides
        self.levelOverrides = levelOverrides
        self.added = added
    }
}

public enum ListKind: String, Sendable {
    case bulleted
    case numbered
}

// MARK: - Unsupported features

/// What an opened file uses that Libretto shows or keeps, but cannot edit,
/// and what it keeps but draws differently from Word or Pages.
public struct UnsupportedFeatureReport: Equatable, Sendable {
    public var features: Set<Feature> = []

    public enum Feature: String, CaseIterable, Sendable {
        case macros
        case shapes
        case contentControls
        case legacyForms
        case editingRestrictions
        case embeddedObjects
        /// A shape, chart or SmartArt diagram drawn more simply than Word draws it,
        /// with no picture of its own to draw instead (see `DrawingObject`).
        case simplifiedObjects

        public var label: String {
            switch self {
            case .macros: return String(localized: "Unsupported.Macros", bundle: .engine)
            case .shapes: return String(localized: "Unsupported.Shapes", bundle: .engine)
            case .contentControls: return String(localized: "Unsupported.ContentControls", bundle: .engine)
            case .legacyForms: return String(localized: "Unsupported.LegacyForms", bundle: .engine)
            case .editingRestrictions: return String(localized: "Unsupported.EditingRestrictions", bundle: .engine)
            case .embeddedObjects: return String(localized: "Unsupported.EmbeddedObjects", bundle: .engine)
            case .simplifiedObjects: return String(localized: "Unsupported.SimplifiedObjects", bundle: .engine)
            }
        }

        /// Kept and editable, but drawn differently from Word or Pages, so
        /// the document may not look as it does there. Remove a feature from
        /// here, and the report, once Libretto draws it as they do.
        public var isDrawnDifferently: Bool {
            switch self {
            case .simplifiedObjects: return true
            case .macros, .shapes, .contentControls, .legacyForms, .editingRestrictions, .embeddedObjects: return false
            }
        }
    }

    public var isEmpty: Bool { features.isEmpty }

    public mutating func insert(_ feature: Feature) {
        features.insert(feature)
    }

    public var orderedFeatures: [Feature] {
        Feature.allCases.filter(features.contains)
    }

    /// What Libretto can show but not edit.
    public var readOnlyFeatures: [Feature] { orderedFeatures.filter { !$0.isDrawnDifferently } }

    /// What Libretto draws differently from Word or Pages.
    public var drawnDifferentlyFeatures: [Feature] { orderedFeatures.filter(\.isDrawnDifferently) }

    public init(features: Set<Feature> = []) {
        self.features = features
    }
}
