import Foundation

extension ChartSpec {
    public struct AxisTitle: Equatable, Hashable, Sendable {
        public let text, edge, color: String
        public let size, rotation: Double
        public let bold: Bool
    }

    public struct TitleLayout {
        public struct Label {
            public let title: AxisTitle
            public let x, y, width: Double
        }
        public let x, y, width, height: Double
        public let labels: [Label]
    }

    public func titleLayout(width: Double, height: Double, legendInset: Double) -> TitleLayout? {
        guard !axisTitles.isEmpty, width.isFinite, height.isFinite else { return nil }
        var left = 8.0, right = width - 8, top = 8 + (headingLayout(width: width, height: height)?.inset ?? 0), bottom = height - 8
        switch legend {
        case .left: left += legendInset
        case .right, .topRight: right -= legendInset
        case .top: top += legendInset
        case .bottom: bottom -= legendInset
        case nil: break
        }
        var placed: [(AxisTitle, Double, Double)] = []
        for item in axisTitles {
            let side = item.edge == "l" || item.edge == "r"
            let angle = item.rotation * .pi / 180
            let along = abs(side ? sin(angle) : cos(angle))
            let across = abs(side ? cos(angle) : sin(angle))
            let available = side ? right - left : bottom - top
            let limit = max(0, min(available * 0.35, available - (side ? 70 : 44)))
            let length = item.text.prefix(256).reduce(0.0) { $0 + ($1.isASCII ? 0.65 : 1) } * item.size
            let line = item.size * 1.4
            let inset = min(limit, 4 + length * across + line * along)
            guard inset >= line else { continue }
            var center = 0.0
            switch item.edge {
            case "l": center = left + inset / 2; left += inset
            case "r": center = right - inset / 2; right -= inset
            case "t": center = top + inset / 2; top += inset
            default: center = bottom - inset / 2; bottom -= inset
            }
            placed.append((item, center, across > 0.001 ? max(1, (inset - line * along - 2) / across) : .infinity))
        }
        guard !placed.isEmpty, right > left, bottom > top else { return nil }
        let labels = placed.map { item, center, limit in
            let side = item.edge == "l" || item.edge == "r"
            return TitleLayout.Label(title: item, x: side ? center : (left + right) / 2,
                                     y: side ? (top + bottom) / 2 : center, width: min(limit, side ? bottom - top : right - left))
        }
        return TitleLayout(x: left, y: top, width: right - left, height: bottom - top, labels: labels)
    }

    public struct ChartText: Equatable, Hashable, Sendable {
        public internal(set) var size = 8.0
        public internal(set) var color = "444444"
        public internal(set) var family = ""
        public internal(set) var bold = false
        public internal(set) var italic = false
    }

    struct LabelStyle: Equatable, Hashable, Sendable {
        var text = ChartText()
        var overrides: [Int: ChartText] = [:]
        var overlay = false
        var hidden: Set<Int> = []
        var values: [String: Double] = [:]
        var edges: Set<String> = []
        var fill: String?
        var border: String?
        var borderWidth = 0.75

        func dimension(_ key: String, _ size: String, extent: Double, origin: Double, length: Double) -> (Double, Double) {
            let start = (edges.contains(key) ? 0 : origin) + (values[key] ?? 0) * extent
            let position = max(0, min(extent, start))
            let requested = values[size].map { $0 * extent - (edges.contains(size) ? position : 0) } ?? length
            let span = min(extent, requested > 0 ? requested : length)
            return (min(position, extent - span), span)
        }
    }

    public struct HeadingRun: Hashable, Sendable {
        public let value: String
        public let font: ChartText
    }

    public struct HeadingLine: Hashable, Sendable {
        public let runs: [HeadingRun]
        public var advance: Double { ceil((runs.map(\.font.size).max() ?? 11) * 1.3) }
    }

    public struct HeadingLayout: Sendable {
        public let x, y, width, height, inset: Double
        public let lines: [HeadingLine]
        public let fill, border: String?
        public let borderWidth: Double
    }

    public func headingLayout(width: Double, height: Double) -> HeadingLayout? {
        guard let title, !title.isEmpty, width.isFinite, height.isFinite, width > 16, height > 16 else { return nil }
        let style = headingStyle
        var lines = headingLines
        if lines.isEmpty {
            lines = title.components(separatedBy: .newlines).map { HeadingLine(runs: [.init(value: $0, font: style.text)]) }
        }
        let naturalHeight = lines.reduce(0.0) { $0 + $1.advance }
        let padding = style.fill != nil || style.border != nil ? 6.0 : 0
        let naturalWidth = lines.map { line in
            var remaining = 256
            var length = 12.0
            for run in line.runs {
                for character in run.value.prefix(remaining) {
                    length += (character.isASCII ? 0.7 : 1.1) * run.font.size
                    remaining -= 1
                }
                if remaining == 0 { break }
            }
            return length
        }.max() ?? width
        let proposed = style.values["w"].map { $0 * width } ?? min(width - 16, naturalWidth)
        let origin = (width - max(1, proposed)) / 2
        let (x, w) = style.dimension("x", "w", extent: width, origin: origin, length: min(width - 16, naturalWidth))
        let (y, h) = style.dimension("y", "h", extent: height, origin: 8, length: min(height - 16, naturalHeight + padding))
        let scale = min(1, max(1, h - padding) / naturalHeight)
        if scale < 1 {
            lines = lines.map { line in
                HeadingLine(runs: line.runs.map { run in
                    var font = run.font
                    font.size = max(1, font.size * scale)
                    return HeadingRun(value: run.value, font: font)
                })
            }
        }
        let inset = style.overlay ? 0 : min(height - 16, max(0, y + h - 3))
        return HeadingLayout(x: x, y: y, width: w, height: h, inset: inset, lines: lines,
                             fill: style.fill, border: style.border, borderWidth: style.borderWidth)
    }

    public struct LegendLayout: Sendable {
        public struct Entry: Sendable {
            public let index: Int
            public let text: ChartText
            public let x, y, width: Double
        }
        public let x, y, width, height: Double
        public let entries: [Entry]
        public let inset: Double
        public let fill, border: String?
        public let borderWidth: Double
    }

    public func legendLayout(width: Double, height: Double) -> LegendLayout? {
        guard let legend, width.isFinite, height.isFinite, width >= 40, height >= 40 else { return nil }
        let names = surface?.ranges ?? (kind == .pie || kind == .doughnut ? categories : series.map(\.name))
        let style = legendStyle
        let visible = names.indices.filter { !style.hidden.contains($0) }
        guard !visible.isEmpty else { return nil }
        let horizontal = legend == .top || legend == .bottom
        let top = 8 + (headingLayout(width: width, height: height)?.inset ?? 0)
        let available = height - top - 8
        let fonts = visible.map { style.overrides[$0] ?? style.text }
        let line = max(13, ceil((fonts.map(\.size).max() ?? 8) * 1.4))
        guard available >= 13 else { return nil }
        let widths = zip(visible, fonts).map { index, font in
            let units = names[index].prefix(256).reduce(0.0) { $0 + ($1.isASCII ? 0.65 : 1.0625) }
            return 16 + units * font.size * (font.bold ? 1.08 : 1)
        }
        let preferred = widths.max() ?? 16
        let padding = style.fill != nil || style.border != nil ? 4.0 : 0.0
        let maxWidth = width - 16
        let total = widths.reduce(0, +)
        let rowCount = ceil(total / (maxWidth - 2 * padding))
        let columnCount = ceil(Double(visible.count) / max(1, floor((available - 2 * padding) / line)))
        let naturalWidth = min(maxWidth, (horizontal ? total : min(width / 3, preferred * columnCount)) + padding * 2)
        let naturalHeight = min(horizontal ? max(line + 2 * padding, available / 2) : available,
                                (horizontal ? rowCount : Double(visible.count)) * line + padding * 2)
        let defaultX = horizontal ? (width - naturalWidth) / 2 : legend == .left ? 8 : width - 8 - naturalWidth
        let defaultY = legend == .bottom ? height - 8 - naturalHeight :
            legend == .top || legend == .topRight ? top : top + (available - naturalHeight) / 2
        let (x, w) = style.dimension("x", "w", extent: width, origin: defaultX, length: naturalWidth)
        let (y, h) = style.dimension("y", "h", extent: height, origin: defaultY, length: naturalHeight)
        let contentWidth = w - padding * 2
        let contentHeight = h - padding * 2
        guard contentWidth >= 10, contentHeight >= 10 else { return nil }
        let rowLimit = max(1, Int(min(Double(visible.count), contentHeight / line)))
        let rows = horizontal ? min(rowLimit, max(1, Int(ceil(total / contentWidth)))) : rowLimit
        let columns = (visible.count + rows - 1) / rows
        let cell = contentWidth / Double(columns)
        let originY = y + max(padding, (h - Double(rows) * line) / 2)
        var entries: [LegendLayout.Entry] = []
        var cursor = x + padding
        let factor = min(1, contentWidth / total)
        for (i, index) in visible.enumerated() {
            let row = horizontal ? i / columns : i % rows
            let column = horizontal ? i % columns : i / rows
            let single = horizontal && rows == 1
            let span = single ? widths[i] * factor : cell
            let left = single ? cursor : x + padding + Double(column) * cell
            let top = originY + Double(row) * line + (line - max(13, ceil(fonts[i].size * 1.4))) / 2
            entries.append(.init(index: index, text: fonts[i], x: left, y: top, width: span))
            cursor += span
        }
        let reserve: Double
        switch legend {
        case .top: reserve = y + h - top + 5
        case .bottom: reserve = height - 8 - y + 5
        case .left: reserve = x + w - 8 + 6
        case .right, .topRight: reserve = width - 8 - x + 6
        }
        let inset = style.overlay ? 0 : max(0, min(reserve, (horizontal ? available : maxWidth) * 0.6))
        return .init(x: x, y: y, width: w, height: h, entries: entries, inset: inset,
                     fill: style.fill, border: style.border, borderWidth: style.borderWidth)
    }
}

extension DrawingObjectReader {
    static func chartFont(_ run: XMLElement, inheriting base: ChartSpec.ChartText) -> ChartSpec.ChartText {
        var font = base
        if let size = run.attribute("sz").flatMap(UInt32.init), size > 0 {
            font.size = min(72, max(4, Double(size) / 100))
        }
        if let bold = run.attribute("b") { font.bold = ["true", "1", "on"].contains(bold) }
        if let italic = run.attribute("i") { font.italic = ["true", "1", "on"].contains(italic) }
        if let ink = color(in: run.firstChild(named: "solidFill")) { font.color = ink }
        if let family = run.firstChild(named: "latin")?.attribute("typeface"), !family.hasPrefix("+") {
            font.family = family
        }
        return font
    }

    static func readHeading(_ title: XMLElement, into chart: inout ChartSpec) {
        chart.headingStyle = labelStyle(title, base: chart.headingStyle)
        guard let rich = title.firstDescendant(atPath: "tx/rich") else { return }
        var base = chart.headingStyle.text
        if let defaults = rich.firstDescendant(atPath: "lstStyle/lvl1pPr/defRPr") {
            base = chartFont(defaults, inheriting: base)
        }
        for paragraph in rich.children(named: "p") {
            let defaults = paragraph.firstDescendant(atPath: "pPr/defRPr").map { chartFont($0, inheriting: base) } ?? base
            var runs: [ChartSpec.HeadingRun] = []
            func endLine() {
                if runs.isEmpty { runs.append(.init(value: "", font: defaults)) }
                chart.headingLines.append(.init(runs: runs))
                runs = []
            }
            for child in paragraph.children {
                if child.name == "br" {
                    endLine()
                } else if let text = child.firstChild(named: "t"), !text.text.isEmpty {
                    let font = child.firstChild(named: "rPr").map { chartFont($0, inheriting: defaults) } ?? defaults
                    runs.append(.init(value: text.text, font: font))
                }
            }
            endLine()
        }
    }

    static func labelStyle(_ legend: XMLElement, base: ChartSpec.LabelStyle = .init()) -> ChartSpec.LabelStyle {
        var style = base
        func enabled(_ node: XMLElement?) -> Bool {
            guard let node else { return false }
            return !["0", "false", "off"].contains(node.attribute("val") ?? "1")
        }
        style.overlay = enabled(legend.firstChild(named: "overlay"))
        func text(_ element: XMLElement, inheriting base: ChartSpec.ChartText) -> ChartSpec.ChartText {
            guard let properties = element.firstChild(named: "txPr") else { return base }
            var font = base
            for path in ["lstStyle/lvl1pPr/defRPr", "p/pPr/defRPr", "p/r/rPr"] {
                guard let run = properties.firstDescendant(atPath: path) else { continue }
                font = chartFont(run, inheriting: font)
            }
            return font
        }
        style.text = text(legend, inheriting: style.text)
        for entry in legend.children(named: "legendEntry") {
            guard let index = entry.firstChild(named: "idx")?.attribute("val").flatMap(Int.init) else { continue }
            if enabled(entry.firstChild(named: "delete")) { style.hidden.insert(index) }
            else { style.overrides[index] = text(entry, inheriting: style.text) }
        }
        if let manual = legend.firstDescendant(atPath: "layout/manualLayout") {
            for key in ["x", "y", "w", "h"] {
                guard let value = manual.firstChild(named: key)?.attribute("val").flatMap(Double.init),
                      value.isFinite, (-1...1).contains(value) else { continue }
                style.values[key] = value
                if manual.firstChild(named: key + "Mode")?.attribute("val") == "edge" { style.edges.insert(key) }
            }
        }
        let properties = legend.firstChild(named: "spPr")
        style.fill = color(in: properties?.firstChild(named: "solidFill"))
        let line = properties?.firstChild(named: "ln")
        style.border = color(in: line?.firstChild(named: "solidFill"))
        if let width = line?.attribute("w").flatMap(Double.init), width.isFinite {
            style.borderWidth = min(10, max(0, width / 12700))
        }
        return style
    }
}
