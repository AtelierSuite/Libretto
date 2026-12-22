import Foundation

/// The headers and footers, as the page backgrounds need them: which each
/// page shows, and where.
///
/// Each section shows its own, and carries on the section before's for any
/// kind it has none of, as Word does; its first page is the section's first.
public struct WordDocumentHeaderFooter: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        public var headers: [HeaderFooterKind: HeaderFooterText] = [:]
        public var footers: [HeaderFooterKind: HeaderFooterText] = [:]
        public var titlePage = false
        /// Points from the page's top and bottom edges.
        public var headerDistance: CGFloat = 35
        public var footerDistance: CGFloat = 35
        /// How the page number shows, such as `lowerRoman`; `nil` for 1, 2, 3.
        public var pageNumberFormat: String?
        /// The number the section's first page takes; `nil` to carry on from the section before.
        public var pageNumberStart: Int?
        public var chapterNumbering: PageSetup.ChapterNumbering?
        public var pageBorders: PageBorders?

        public init(
            headers: [HeaderFooterKind: HeaderFooterText] = [:],
            footers: [HeaderFooterKind: HeaderFooterText] = [:],
            titlePage: Bool = false,
            headerDistance: CGFloat = 35,
            footerDistance: CGFloat = 35,
            pageNumberFormat: String? = nil,
            pageNumberStart: Int? = nil,
            chapterNumbering: PageSetup.ChapterNumbering? = nil,
            pageBorders: PageBorders? = nil
        ) {
            self.headers = headers
            self.footers = footers
            self.titlePage = titlePage
            self.headerDistance = headerDistance
            self.footerDistance = footerDistance
            self.pageNumberFormat = pageNumberFormat
            self.pageNumberStart = pageNumberStart
            self.chapterNumbering = chapterNumbering
            self.pageBorders = pageBorders
        }
    }

    public var sections: [Section] = [Section()]
    /// Which section each page is in, as laid out; pages past the end are in the last.
    public var pageSections: [Int] = []
    /// The number of the chapter heading each page is in, where its section leads page numbers with one.
    public var pageChapters: [Int: String] = [:]
    public var evenAndOdd = false
    private var running: [String: [Int: [String]]] = [:]

    func styleText(_ name: String, on page: Int, last: Bool) -> String? {
        guard let entries = running[name.lowercased()] else { return nil }
        if let values = entries[page] { return last ? values.last : values.first }
        if let previous = entries.keys.filter({ $0 < page }).max() { return entries[previous]?.last }
        if let following = entries.keys.filter({ $0 > page }).min() { return entries[following]?.first }
        return nil
    }

    public init() {}

    public init(document: WordDocument, sections setups: [PageSetup]? = nil, pageSections: [Int] = []) {
        var headers: [HeaderFooterKind: HeaderFooterText] = [:]
        var footers: [HeaderFooterKind: HeaderFooterText] = [:]
        sections = (setups ?? [document.pageSetup]).map { setup in
            for kind in HeaderFooterKind.allCases {
                if let id = setup.headerFooters.headers[kind] { headers[kind] = document.headerFooters[id] }
                if let id = setup.headerFooters.footers[kind] { footers[kind] = document.headerFooters[id] }
            }
            return Section(
                headers: headers, footers: footers, titlePage: setup.headerFooters.titlePage,
                headerDistance: CGFloat(setup.headerDistance) / 20, footerDistance: CGFloat(setup.footerDistance) / 20,
                pageNumberFormat: setup.pageNumberFormat, pageNumberStart: setup.pageNumberStart,
                chapterNumbering: setup.chapterNumbering, pageBorders: setup.pageBorders
            )
        }
        if sections.isEmpty { sections = [Section()] }
        self.pageSections = pageSections
        evenAndOdd = document.evenAndOddHeaders
    }

    public func section(forPage index: Int) -> Section {
        let section = index < pageSections.count ? pageSections[index] : sections.count - 1
        return sections[min(max(0, section), sections.count - 1)]
    }

    public func sectionPageCount(forPage page: Int, total: Int) -> Int {
        guard sections.count > 1 else { return total }
        let index = sectionIndex(forPage: page)
        return (0..<total).count { sectionIndex(forPage: $0) == index }
    }

    private func sectionIndex(forPage index: Int) -> Int {
        min(max(0, index < pageSections.count ? pageSections[index] : sections.count - 1), sections.count - 1)
    }

    /// The number page `index` shows: one more than the page before's, or
    /// the section's start on the first page of a section that starts over.
    public func pageNumber(forPage index: Int) -> Int {
        pageNumbers(count: index + 1).last ?? 1
    }

    /// What leads page `index`'s number, such as `2-`, if its section numbers pages by chapter.
    public func chapterPrefix(forPage index: Int) -> String? {
        guard let numbering = section(forPage: index).chapterNumbering, let chapter = pageChapters[index] else { return nil }
        return chapter + numbering.separator
    }

    /// The numbers the first `count` pages show, worked out in one pass.
    public func pageNumbers(count: Int) -> [Int] {
        var numbers: [Int] = []
        numbers.reserveCapacity(max(1, count))
        var number = 0
        for page in 0..<max(1, count) {
            let section = sectionIndex(forPage: page)
            let startsSection = page == 0 || sectionIndex(forPage: page - 1) != section
            if startsSection, let start = sections[section].pageNumberStart {
                number = start
            } else {
                number += 1
            }
            numbers.append(number)
        }
        return numbers
    }

    /// The lines around page `index`, if its section draws them there.
    public func pageBorders(forPage index: Int) -> PageBorders? {
        let section = sectionIndex(forPage: index)
        guard let borders = sections[section].pageBorders else { return nil }
        let isFirst = index == 0 || sectionIndex(forPage: index - 1) != section
        switch borders.display {
        case .allPages: return borders
        case .firstPage: return isFirst ? borders : nil
        case .notFirstPage: return isFirst ? nil : borders
        }
    }

    private func kind(forPage index: Int) -> HeaderFooterKind {
        let section = index < pageSections.count ? pageSections[index] : sections.count - 1
        let isFirst = index == 0 || (index < pageSections.count && pageSections[index - 1] != section)
        if isFirst, self.section(forPage: index).titlePage { return .first }
        if evenAndOdd, index % 2 == 1 { return .even }
        return .default
    }

    /// What page `index` shows, if anything: an empty header shows nothing.
    public func header(forPage index: Int) -> HeaderFooterText? {
        section(forPage: index).headers[kind(forPage: index)].flatMap { $0.isBlank ? nil : $0 }
    }

    public func footer(forPage index: Int) -> HeaderFooterText? {
        section(forPage: index).footers[kind(forPage: index)].flatMap { $0.isBlank ? nil : $0 }
    }
}

/// The notes each page sets at its foot, and the room they take.
public struct PageNotes: Equatable {
    public var byPage: [Int: [NSAttributedString]] = [:]
    public var heights: [Int: CGFloat] = [:]

    public struct Separator: Equatable {
        public enum Rule { case none, short, full }
        var rule: Rule
        var label: NSAttributedString
    }
    public var separators: [Int: Separator] = [:]
    public var tops: [Int: CGFloat] = [:]

    public init(byPage: [Int: [NSAttributedString]] = [:], heights: [Int: CGFloat] = [:], tops: [Int: CGFloat] = [:], separators: [Int: Separator] = [:]) {
        self.separators = separators
        self.tops = tops
        self.byPage = byPage
        self.heights = heights
    }
}

#if canImport(UIKit) || canImport(AppKit)
extension WordDocumentHeaderFooter {
    /// The headers and footers for the pages as `layout` set them.
    public init(document: WordDocument, layout: PageLayoutManager, pages: Int) {
        self.init(document: document, sections: layout.sections.map(\.setup), pageSections: layout.pageSections)
        pageChapters = layout.pageChapters(pages: pages)
        let needed = Set(document.headerFooters.values.flatMap(\.styleReferences).map { $0.style.lowercased() })
        guard !needed.isEmpty, let storage = layout.textStorage else { return }
        let string = storage.string as NSString
        var resolved: [String: [Int: [String]]] = [:]
        var seen: Set<UUID> = []
        storage.enumerateAttribute(.librettoParagraph, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let paragraph = (value as? ParagraphBox)?.paragraph, seen.insert(paragraph.id).inserted,
                  let id = paragraph.properties.styleID else { return }
            var keys = Set([id.lowercased()])
            if let name = document.styles.styles[id]?.name { keys.insert(name.lowercased()) }
            if let level = document.styles.headingLevel(ofStyle: id) { keys.insert(String(level)) }
            keys.formIntersection(needed)
            guard !keys.isEmpty else { return }
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            guard glyph < layout.numberOfGlyphs else { return }
            let page = layout.geometry.page(containing: layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).midY)
            let title = string.substring(with: string.paragraphRange(for: range)).trimmed
            for key in keys { resolved[key, default: [:]][page, default: []].append(title) }
        }
        running = resolved
    }
}
#endif
