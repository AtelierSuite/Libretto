#if canImport(UIKit) || canImport(AppKit)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Draws tables, row by row, as pictures for the page view's text.
public enum TableRenderer: Sendable {
    #if os(macOS)
    private static let textOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin]
    #else
    private static let textOptions: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    #endif

    /// Word's default cell margins.
    public static let horizontalPadding: CGFloat = 5.4
    public static let verticalPadding: CGFloat = 1.5

    /// Each column's width in points, fitted to the text width when the
    /// table's own grid would be wider.
    public static func columnWidths(_ table: Table, availableWidth: CGFloat) -> [CGFloat] {
        table.layoutWidths(available: availableWidth).map { CGFloat($0) }
    }

    public static func cellBounds(_ table: Table, widths: [CGFloat], column: Int, span: Int) -> (x: CGFloat, width: CGFloat) {
        let end = column + max(1, span)
        let x = table.rightToLeft ? widths.dropFirst(end).reduce(0, +) : widths.prefix(column).reduce(0, +)
        return (x, widths.dropFirst(column).prefix(max(1, span)).reduce(0, +))
    }

    public static func columnWidths(_ table: Table, context: RenderContext) -> [CGFloat] {
        guard table.autoFit else { return columnWidths(table, availableWidth: context.contentWidth) }
        let appearances = TableStyling.resolvedAppearances(of: table, styles: context.styles)
        return fittedWidths(table, appearances: appearances, context: context)
    }

    private static func fittedWidths(_ table: Table, appearances: [[CellAppearance]], context: RenderContext) -> [CGFloat] {
        let widths = columnWidths(table, availableWidth: context.contentWidth)
        guard table.autoFit else { return widths }
        var minima = widths.map { _ in CGFloat(1) }
        for (r, row) in table.rows.enumerated() {
            var column = 0
            for (i, cell) in row.cells.enumerated() {
                let span = max(1, cell.gridSpan)
                defer { column += span }
                guard cell.verticalMerge != .continue, cell.textDirection == .horizontal, !cell.fitText else { continue }
                let appearance = appearances[r][i]
                let text = cellText(cell, context: TableStyling.context(context, for: appearance))
                let padding = appearance.margins.left + appearance.margins.right + row.spacing(in: table)
                var longest: CGFloat = 0
                if cell.noWrap {
                    longest = text.size().width
                } else {
                    let string = text.string
                    for match in string.matches(of: #/\p{Han}|\p{Hiragana}|\p{Katakana}|[^\s\p{Han}\p{Hiragana}\p{Katakana}]+/#) {
                        let range = NSRange(match.range, in: string)
                        longest = max(longest, text.attributedSubstring(from: range).size().width)
                    }
                }
                let share = (ceil(longest) + padding + 1) / CGFloat(span)
                for index in column..<(column + span) { minima[index] = max(minima[index], share) }
            }
        }
        let required = minima.reduce(0, +)
        let target = min(context.contentWidth, max(required, widths.reduce(0, +)))
        if required >= target { return minima.map { $0 * target / required } }
        let spare = zip(widths, minima).map { max(0, $0 - $1) }
        let total = spare.reduce(0, +)
        guard total > 0 else { return widths }
        return zip(minima, spare).map { $0 + $1 * (target - required) / total }
    }

    public static func rowImages(_ table: Table, context: RenderContext) -> [(rowID: TableRow.ID, image: PlatformImage)] {
        renderedRows(table, context: context).map { ($0.rowID, $0.image) }
    }

    struct CellSlice {
        let storage: NSTextStorage
        let manager: NSLayoutManager
        let glyphs: NSRange
        let height: CGFloat
    }

    static func slices(_ text: NSAttributedString, size: CGSize) -> [CellSlice] {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        #if os(macOS)
        manager.usesFontLeading = false
        #endif
        storage.addLayoutManager(manager)
        var result: [CellSlice] = []
        var next = 0
        let count = manager.numberOfGlyphs
        while next < count {
            let container = NSTextContainer(size: size)
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            let glyphs = manager.glyphRange(for: container)
            guard glyphs.location == next, glyphs.length > 0 else { return [] }
            let height = ceil(manager.usedRect(for: container).maxY)
            result.append(CellSlice(storage: storage, manager: manager, glyphs: glyphs, height: height))
            next = NSMaxRange(glyphs)
        }
        return result
    }

    static func renderedRows(_ table: Table, context: RenderContext, onPage: Bool = false, depth: Int = 0) -> [(rowID: TableRow.ID, image: PlatformImage, widths: [CGFloat])] {
        let appearances = TableStyling.resolvedAppearances(of: table, styles: context.styles)
        let widths = fittedWidths(table, appearances: appearances, context: context)
        let tableWidth = widths.reduce(0, +)
        let ink = context.defaultTextColor
        // A table with no lines at all shows where its cells are, faintly.
        let showsGridlines = !appearances.contains { $0.contains { !$0.borders.isEmpty } }
        let gridline = ink.withAlphaComponent(0.18)

        typealias Cell = (
            frame: CGRect, text: NSAttributedString?, textHeight: CGFloat, fill: PlatformColor?, continues: Bool,
            appearance: CellAppearance, direction: ShapeSpec.TextDirection, lineWidth: CGFloat?, fit: Bool,
            before: CGFloat, after: CGFloat
        )
        var overflow: [Int: [[CellSlice]]] = [:]
        var measured = table.rows.enumerated().map { rowIndex, row -> (cells: [Cell], height: CGFloat, gap: CGFloat) in
            var column = 0
            var cells: [Cell] = []
            let gap = min(CGFloat(row.spacing(in: table)), max(0, (widths.min() ?? 1) - 1))
            var height: CGFloat = 14
            for (cellIndex, cell) in row.cells.enumerated() {
                var appearance = appearances[rowIndex][cellIndex]
                if gap > 0 {
                    func strokeWidth(_ side: TableBorders.Side) -> Double {
                        guard let line = appearance.borders[side] else { return 0 }
                        return max(0.25, Double(line.size) / 8)
                    }
                    appearance.margins.top += strokeWidth(.top)
                    appearance.margins.bottom += strokeWidth(.bottom)
                    appearance.margins.left += strokeWidth(.left)
                    appearance.margins.right += strokeWidth(.right)
                }
                let margins = appearance.margins
                let span = max(1, cell.gridSpan)
                let bounds = cellBounds(table, widths: widths, column: column, span: span)
                let x = bounds.x + gap / 2
                let width = max(1, bounds.width - gap)
                column += span
                let continues = cell.verticalMerge == .continue
                var before: CGFloat = 0, after: CGFloat = 0
                let text = continues ? nil : cellText(cell, context: context, appearance: appearance, before: &before, after: &after,
                                                     width: max(1, width - margins.left - margins.right), depth: depth)
                var textHeight: CGFloat = 0
                var lineWidth: CGFloat?
                if let text {
                    let vertical = cell.textDirection != .horizontal
                    let measure = vertical ? max(1, context.contentHeight * 0.9) : max(1, width - margins.left - margins.right)
                    if !vertical && (cell.noWrap || cell.fitText) {
                        let natural = text.boundingRect(
                            with: CGSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude),
                            options: textOptions, context: nil
                        )
                        lineWidth = max(measure, ceil(natural.width) + 1)
                    }
                    let bounds = text.boundingRect(
                        with: CGSize(width: lineWidth ?? measure, height: .greatestFiniteMagnitude),
                        options: textOptions, context: nil
                    )
                    let padding = text.emphasisPadding(in: NSRange(location: 0, length: text.length))
                    var measuredHeight = ceil(bounds.height)
                    if !vertical, text.string.contains(TextCharacters.attachment) {
                        let size = CGSize(width: lineWidth ?? measure, height: 1_000_000)
                        measuredHeight = slices(text, size: size).first?.height ?? measuredHeight
                    }
                    textHeight = measuredHeight + padding.above + padding.below + before + after
                    height = max(height, (vertical ? ceil(bounds.width) : textHeight) + margins.top + margins.bottom)
                }
                let fill = appearance.fillHex.flatMap { AdaptiveColor.platformColor(hex: $0, for: context.scheme, isText: false) }
                cells.append((CGRect(x: x, y: 0, width: width, height: 0), text, textHeight, fill, continues, appearance,
                              cell.textDirection, lineWidth, cell.fitText, before, after))
            }
            height += gap
            if let twips = row.height {
                let fixed = CGFloat(twips) / 20
                height = row.isHeightExact ? fixed : max(height, fixed)
            }
            let limit = max(1, context.contentHeight - 8)
            if height > context.contentHeight * 0.9, !row.isHeightExact,
               row.cells.allSatisfy({ $0.verticalMerge == nil && $0.textDirection == .horizontal }) {
                let parts = cells.map { cell -> [CellSlice] in
                    guard let text = cell.text, text.length > 0 else { return [] }
                    let margins = cell.appearance.margins
                    let padding = text.emphasisPadding(in: NSRange(location: 0, length: text.length))
                    let width = cell.lineWidth ?? max(1, cell.frame.width - margins.left - margins.right)
                    let available = max(1, limit - gap - margins.top - margins.bottom - padding.above - padding.below
                                        - cell.before - cell.after)
                    return slices(text, size: CGSize(width: width, height: available))
                }
                if parts.contains(where: { $0.count > 1 }) {
                    overflow[rowIndex] = parts
                }
                height = min(height, limit)
            } else {
                height = min(height, context.contentHeight * 0.9)
            }
            return (cells, height, gap)
        }
        for merge in table.verticalMerges {
            let head = merge[0]
            let source = measured[head.row].cells[head.cell]
            let total = merge.reduce(CGFloat.zero) { $0 + ceil(measured[$1.row].height) }
            var offset: CGFloat = 0
            for part in merge {
                var cell = source
                cell.continues = part.row != head.row
                cell.appearance.borders = appearances[part.row][part.cell].borders
                cell.frame.origin.y = -offset
                cell.frame.size.height = total
                measured[part.row].cells[part.cell] = cell
                offset += ceil(measured[part.row].height)
            }
        }
        typealias Picture = (TableRow.ID, PlatformImage, [CGFloat])
        func render(_ rowIndex: Int, part: Int, last: Bool) -> [Picture] {
            let row = table.rows[rowIndex]
            var cells = measured[rowIndex].cells
            var height = measured[rowIndex].height
            let gap = measured[rowIndex].gap
            let fragments = overflow[rowIndex]
            if let fragments {
                height = 14
                for index in cells.indices {
                    let pieces = fragments[index]
                    guard pieces.indices.contains(part) else {
                        if part > 0 { cells[index].text = nil }
                        continue
                    }
                    let margins = cells[index].appearance.margins
                    let piece = pieces[part]
                    let range = piece.manager.characterRange(forGlyphRange: piece.glyphs, actualGlyphRange: nil)
                    let padding = piece.storage.emphasisPadding(in: range)
                    if part > 0 { cells[index].before = 0 }
                    if part + 1 < pieces.count { cells[index].after = 0 }
                    cells[index].textHeight = piece.height + padding.above + padding.below + cells[index].before + cells[index].after
                    height = max(height, cells[index].textHeight + margins.top + margins.bottom + gap)
                }
            }
            let isLastRow = last && rowIndex == table.rows.count - 1
            let inset = min(gap, max(0, height - 1)) / 2

            let size = CGSize(width: ceil(tableWidth) + 1, height: ceil(height) + (isLastRow ? 1 : 0))
            let canSplit = onPage && table.position == nil && !row.cannotSplit && !row.isHeader
                && !row.isHeightExact && row.cells.allSatisfy { cell in
                    cell.verticalMerge == nil && cell.textDirection == .horizontal && cell.blocks.allSatisfy {
                        if case .table = $0 { return true }
                        guard case .paragraph(let paragraph) = $0 else { return false }
                        let properties = context.styles.resolvedParagraphProperties(paragraph.properties)
                        return properties.keepLines != true && properties.keepNext != true
                    }
                }
            var lines: [CGRect] = []
            func record(_ manager: NSLayoutManager, _ range: NSRange, _ origin: CGPoint) {
                guard canSplit else { return }
                manager.enumerateLineFragments(forGlyphRange: range) { frame, used, _, glyphs, _ in
                    var extent = used
                    let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                    manager.textStorage?.enumerateAttribute(.attachment, in: characters) { value, span, _ in
                        guard let attachment = value as? NSTextAttachment else { return }
                        let glyph = manager.glyphIndexForCharacter(at: span.location)
                        let baseline = frame.minY + manager.location(forGlyphAt: glyph).y
                        let bounds = attachment.bounds
                        let ink = CGRect(x: 0, y: baseline - bounds.maxY, width: bounds.width, height: bounds.height)
                        extent = extent.union(ink.offsetBy(dx: 0, dy: -0.5)).union(ink)
                    }
                    lines.append(extent.offsetBy(dx: 0, dy: origin.y))
                }
            }
            let image = PlatformImage.drawn(size: size) { graphics in
                for (cellIndex, cell) in cells.enumerated() {
                    let frame = CGRect(x: cell.frame.minX + 0.5, y: cell.frame.minY + inset, width: cell.frame.width,
                                       height: (cell.frame.height > 0 ? cell.frame.height : height) - 2 * inset)
                    if let pattern = cell.appearance.shadingPattern {
                        pattern.draw(in: frame, context: graphics, scheme: context.scheme)
                    } else if let fill = cell.fill {
                        fill.setFill()
                        graphics.fill(frame)
                    }
                    if let text = cell.text {
                        let margins = cell.appearance.margins
                        var textFrame = CGRect(
                            x: frame.minX + margins.left, y: frame.minY + margins.top,
                            width: frame.width - margins.left - margins.right, height: frame.height - margins.top - margins.bottom
                        )
                        graphics.saveGState()
                        graphics.clip(to: frame)
                        var cellTextHeight = cell.textHeight
                        if cell.direction != .horizontal {
                            graphics.translateBy(x: textFrame.midX, y: textFrame.midY)
                            graphics.rotate(by: cell.direction == .down ? .pi / 2 : -.pi / 2)
                            textFrame = CGRect(x: -textFrame.height / 2, y: -textFrame.width / 2,
                                               width: textFrame.height, height: textFrame.width)
                            cellTextHeight = ceil(text.boundingRect(
                                with: CGSize(width: max(1, textFrame.width), height: .greatestFiniteMagnitude),
                                options: textOptions, context: nil
                            ).height)
                        }
                        // Text shorter than its cell sits where the cell says.
                        let spare = max(0, textFrame.height - cellTextHeight)
                        switch cell.appearance.verticalAlignment {
                        case .top: break
                        case .center: textFrame.origin.y += spare / 2
                        case .bottom: textFrame.origin.y += spare
                        }
                        if cell.appearance.verticalAlignment != .top { textFrame.size.height -= spare }
                        if let width = cell.lineWidth, textFrame.width > 0, width > textFrame.width {
                            graphics.clip(to: textFrame)
                            graphics.translateBy(x: textFrame.minX, y: 0)
                            if cell.fit { graphics.scaleBy(x: textFrame.width / width, y: 1) }
                            textFrame.origin.x = 0
                            textFrame.size.width = width
                        }
                        let piece = fragments?[cellIndex].indices.contains(part) == true ? fragments?[cellIndex][part] : nil
                        let range = piece.map { $0.manager.characterRange(forGlyphRange: $0.glyphs, actualGlyphRange: nil) }
                            ?? NSRange(location: 0, length: text.length)
                        let padding = text.emphasisPadding(in: range)
                        textFrame.origin.y += padding.above + cell.before
                        textFrame.size.height = max(0, textFrame.height - cell.before)
                        var bordered = false
                        text.enumerateAttribute(.librettoCharacterBorder, in: range) { value, _, stop in
                            if value != nil { bordered = true; stop.pointee = true }
                        }
                        if let piece {
                            let manager = piece.manager
                            record(manager, piece.glyphs, textFrame.origin)
                            manager.drawBackground(forGlyphRange: piece.glyphs, at: textFrame.origin)
                            manager.drawCharacterBorders(for: piece.glyphs, at: textFrame.origin, scheme: context.scheme)
                            manager.drawGlyphs(forGlyphRange: piece.glyphs, at: textFrame.origin)
                            manager.drawEmphasis(for: piece.glyphs, at: textFrame.origin)
                        } else if canSplit || bordered || padding.above + padding.below > 0 {
                            let storage = NSTextStorage(attributedString: text)
                            let manager = NSLayoutManager()
                            #if os(macOS)
                            manager.usesFontLeading = false
                            #endif
                            let container = NSTextContainer(size: textFrame.size)
                            container.lineFragmentPadding = 0
                            manager.addTextContainer(container)
                            storage.addLayoutManager(manager)
                            let glyphs = manager.glyphRange(for: container)
                            record(manager, glyphs, textFrame.origin)
                            manager.drawBackground(forGlyphRange: glyphs, at: textFrame.origin)
                            manager.drawCharacterBorders(for: glyphs, at: textFrame.origin, scheme: context.scheme)
                            manager.drawGlyphs(forGlyphRange: glyphs, at: textFrame.origin)
                            manager.drawEmphasis(for: glyphs, at: textFrame.origin)
                        } else {
                            text.draw(with: textFrame, options: textOptions, context: nil)
                        }
                        graphics.restoreGState()
                    }
                }
                // Lines over the fills: each cell's leading and top ones, and the table's last.
                for (cellIndex, cell) in cells.enumerated() {
                    let frame = CGRect(x: cell.frame.minX + 0.5, y: inset, width: cell.frame.width, height: height - 2 * inset)
                    var sides: [(TableBorders.Side, CGPoint, CGPoint)] = [
                        (.left, CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.minX, y: frame.maxY)),
                    ]
                    if gap > 0 || cellIndex == (table.rightToLeft ? 0 : cells.count - 1) {
                        sides.append((.right, CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.maxY)))
                    }
                    if part == 0 && !cell.continues { sides.append((.top, CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY))) }
                    let endsCell = cell.frame.height == 0 || cell.frame.maxY <= ceil(height)
                    if last && endsCell && (isLastRow || gap > 0 || table.rows[rowIndex + 1].spacing(in: table) > 0) { sides.append((.bottom, CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY))) }
                    for (side, start, end) in sides {
                        if let line = cell.appearance.borders[side] {
                            let color = line.colorHex.flatMap { AdaptiveColor.platformColor(hex: $0, for: context.scheme, isText: true) }
                            stroke(line, from: start, to: end, color: color ?? ink, in: graphics, size: size)
                        } else if showsGridlines {
                            stroke(BorderLine(style: "single", size: 4), from: start, to: end, color: gridline, in: graphics, size: size)
                        }
                    }
                }
            }
            let whole: [Picture] = [(row.id, image, widths)]
            guard lines.count > 1, let pixels = image.cgImage else { return whole }
            let scale = CGFloat(pixels.height) / size.height
            // A break must clear the text in every column.
            var edges: [CGFloat] = [0]
            var bottom: CGFloat = 0
            for line in lines.sorted(by: { $0.minY < $1.minY }) {
                let edge = (line.minY * scale).rounded() / scale
                if bottom > 0, edge * scale >= (bottom * scale).rounded(), edge - (edges.last ?? 0) >= 14, size.height - edge >= 14 {
                    edges.append(edge)
                }
                bottom = max(bottom, line.maxY)
            }
            guard edges.count > 1 else { return whole }
            edges.append(size.height)
            var pictures: [Picture] = []
            for (top, end) in zip(edges, edges.dropFirst()) {
                let rect = CGRect(x: 0, y: (top * scale).rounded(), width: CGFloat(pixels.width), height: ((end - top) * scale).rounded())
                guard let strip = image.cropped(toPixels: rect) else { return whole }
                pictures.append((row.id, strip, widths))
            }
            return pictures
        }
        return table.rows.indices.flatMap { index in
            let count = overflow[index]?.map(\.count).max() ?? 1
            return (0..<count).flatMap { render(index, part: $0, last: $0 == count - 1) }
        }
    }

    /// One border line, kept whole inside the picture at its edges.
    private static func stroke(
        _ line: BorderLine, from start: CGPoint, to end: CGPoint, color: PlatformColor, in graphics: CGContext, size: CGSize
    ) {
        let width = max(0.25, CGFloat(line.size) / 8)
        let isDouble = line.style.lowercased().contains("double")
        let total = isDouble ? width * 3 : width
        func kept(_ value: CGFloat, within limit: CGFloat) -> CGFloat { min(max(value, total / 2), max(total / 2, limit - total / 2)) }
        let isHorizontal = abs(start.y - end.y) < 0.01
        var from = start, to = end
        if isHorizontal {
            from.y = kept(from.y, within: size.height)
            to.y = from.y
        } else {
            from.x = kept(from.x, within: size.width)
            to.x = from.x
        }
        graphics.saveGState()
        graphics.setStrokeColor(color.cgColor)
        graphics.setLineWidth(width)
        switch line.style {
        case "dotted": graphics.setLineDash(phase: 0, lengths: [width, width * 2])
        case "dashed", "dashSmallGap": graphics.setLineDash(phase: 0, lengths: [width * 4, width * 3])
        case "dotDash": graphics.setLineDash(phase: 0, lengths: [width * 4, width * 2, width, width * 2])
        default: break
        }
        let offsets: [CGFloat] = isDouble ? [-width, width] : [0]
        for offset in offsets {
            graphics.move(to: CGPoint(x: from.x + (isHorizontal ? 0 : offset), y: from.y + (isHorizontal ? offset : 0)))
            graphics.addLine(to: CGPoint(x: to.x + (isHorizontal ? 0 : offset), y: to.y + (isHorizontal ? offset : 0)))
        }
        graphics.strokePath()
        graphics.restoreGState()
    }

    /// A cell's paragraphs as text, styled as they would be in the body.
    public static func cellText(_ cell: TableCell, context: RenderContext) -> NSAttributedString {
        var before: CGFloat = 0, after: CGFloat = 0
        return cellText(cell, context: context, appearance: nil, before: &before, after: &after)
    }

    private static func cellText(
        _ cell: TableCell, context base: RenderContext, appearance: CellAppearance?, before: inout CGFloat, after: inout CGFloat,
        width: CGFloat? = nil, depth: Int = 0
    ) -> NSAttributedString {
        var context = appearance.map { TableStyling.context(base, for: $0) } ?? base
        if let width { context.contentWidth = width }
        let interiorStyles = context.styles
        let separateEdges = appearance != nil && cell.textDirection == .horizontal
        let output = NSMutableAttributedString()
        var labeler = ListLabeler(context: context)
        for (index, block) in cell.blocks.enumerated() {
            switch block {
            case .paragraph(let paragraph):
                let label = labeler.label(for: paragraph.properties)
                let isLast = index == cell.blocks.count - 1
                if let appearance {
                    context.styles.defaultParagraphProperties = appearance.paragraphDefaults(
                        base.styles.defaultParagraphProperties, first: index == 0, last: isLast
                    )
                }
                var (text, _) = DocumentRenderer.render(paragraph, label: label, context: context, withMark: !isLast)
                if let label, !label.text.isEmpty {
                    let prefixed = NSMutableAttributedString(
                        string: label.text + "\t",
                        attributes: text.length > 0 ? text.attributes(at: 0, effectiveRange: nil) : [:]
                    )
                    prefixed.append(text)
                    text = prefixed
                }
                let range = NSRange(location: 0, length: text.length)
                let padding = text.emphasisPadding(in: range)
                let resolved = context.styles.resolvedParagraphProperties(paragraph.properties)
                let spacing = interiorStyles.paragraphSpacing(resolved, in: cell.blocks, at: index)
                let changesSpacing = spacing.before != (resolved.spacingBefore ?? 0) || spacing.after != (resolved.spacingAfter ?? 0)
                let first = separateEdges && index == 0
                let last = separateEdges && isLast
                if text.length > 0, padding.above + padding.below > 0 || changesSpacing || first || last,
                   let style = (text.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
                    as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                    style.paragraphSpacingBefore = CGFloat(spacing.before) / 20
                    style.paragraphSpacing = CGFloat(spacing.after) / 20
                    // Text drawing omits the spacing outside the first and last paragraphs.
                    if first {
                        before = style.paragraphSpacingBefore
                        style.paragraphSpacingBefore = 0
                    }
                    if last {
                        after = style.paragraphSpacing
                        style.paragraphSpacing = 0
                    }
                    style.lineSpacing += padding.above + padding.below
                    let spaced = NSMutableAttributedString(attributedString: text)
                    spaced.addAttribute(.paragraphStyle, value: style, range: range)
                    text = spaced
                }
                output.append(text)
            case .table(let nested):
                if let width, depth < 4, width >= 2 {
                    var inner = context
                    inner.contentWidth = width - 1
                    let rows = renderedRows(nested, context: inner, depth: depth + 1)
                    let size = CGSize(width: rows.map { $0.image.size.width }.max() ?? 0,
                                      height: rows.reduce(0) { $0 + $1.image.size.height })
                    if size.width > 0, size.width <= 4096, size.height > 0, size.height < inner.contentHeight * 0.9 {
                        let attachment = NSTextAttachment()
                        attachment.image = PlatformImage.drawn(size: size) { _ in
                            var y: CGFloat = 0
                            for row in rows {
                                row.image.drawUpright(in: CGRect(origin: CGPoint(x: 0, y: y), size: row.image.size))
                                y += row.image.size.height
                            }
                        }
                        let scale = min(1, width / size.width)
                        attachment.bounds = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
                        let style = NSMutableParagraphStyle()
                        style.alignment = nested.visualAlignment == .center ? .center : nested.visualAlignment == .trailing ? .right : .left
                        let attributes: [NSAttributedString.Key: Any] = [.font: DocumentRenderer.blockFont, .paragraphStyle: style]
                        output.append(NSAttributedString(string: TextCharacters.attachment,
                            attributes: attributes.merging([.attachment: attachment]) { _, value in value }))
                        if index + 1 < cell.blocks.count { output.append(NSAttributedString(string: "\n", attributes: attributes)) }
                        continue
                    }
                }
                output.append(NSAttributedString(
                    string: nested.rows.map { $0.cells.map(\.plainText).joined(separator: " | ") }.joined(separator: "\n")
                        + "\n",
                    attributes: [.font: PlatformFont.systemFont(ofSize: 9), .foregroundColor: context.defaultTextColor]
                ))
            case .preserved(let preserved):
                // What it holds, as the cell's own paragraphs are.
                let content = PreservedRenderer.shownContent(preserved)
                guard !content.isEmpty else { continue }
                let text = NSMutableAttributedString(attributedString: cellText(TableCell(blocks: content), context: context))
                if index < cell.blocks.count - 1, !text.string.hasSuffix("\n") {
                    let attributes = text.length > 0 ? text.attributes(at: text.length - 1, effectiveRange: nil) : [:]
                    text.append(NSAttributedString(string: "\n", attributes: attributes))
                }
                output.append(text)
            }
        }

        var equations: [(NSRange, String)] = []
        output.enumerateAttribute(.librettoToken, in: NSRange(location: 0, length: output.length)) { value, range, _ in
            guard width == nil, let box = value as? InlineBox, case .paragraphChild(let xml, let display) = box.inline.content,
                  MathRenderer.isEquation(xml) else { return }
            equations.append((range, display ?? ""))
        }
        for (range, text) in equations.reversed() {
            let attributes = output.attributes(at: range.location, effectiveRange: nil)
            output.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: attributes))
        }
        // Hidden text is left out of the drawing, as the page leaves it out; paragraph marks stay.
        var hidden: [NSRange] = []
        output.enumerateAttribute(.librettoHidden, in: NSRange(location: 0, length: output.length)) { value, range, _ in
            if value != nil { hidden.append(range) }
        }
        for range in hidden.reversed() {
            let kept = (output.string as NSString).substring(with: range).filter { $0 == "\n" }
            output.replaceCharacters(in: range, with: NSAttributedString(
                string: kept, attributes: output.attributes(at: range.location, effectiveRange: nil)
            ))
        }
        if width == nil { output.removeAttribute(.attachment, range: NSRange(location: 0, length: output.length)) }
        return output
    }
}
#endif
