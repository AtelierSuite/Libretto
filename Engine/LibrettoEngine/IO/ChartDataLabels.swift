import Foundation

extension ChartSpec {
    public struct DataLabel: Equatable, Hashable, Sendable {
        public let text: String
        public let x: Double
        public var y: Double
        public let dx, dy: Int
        var seriesIndex = 0
        var outside = false
        public internal(set) var shiftX = 0.0, shiftY = 0.0
        public internal(set) var edgeX = false, edgeY = false
        public internal(set) var leader: Leader?

        public struct Leader: Equatable, Hashable, Sendable {
            public let x, y: Double
            public let color: String
            public let width: Double
        }
    }

    public var hasOutsideLabels: Bool { dataLabels.contains(where: \.outside) }

    public func positionedLabels(width: Double, height: Double) -> [DataLabel] {
        var labels = dataLabels
        for i in labels.indices {
            labels[i].shiftX *= width
            labels[i].shiftY *= height
        }
        for side in [-1, 1] {
            let indices = labels.indices.filter { labels[$0].outside && labels[$0].dx == side &&
                !labels[$0].edgeY && labels[$0].shiftY == 0 }.sorted { labels[$0].y < labels[$1].y }
            guard indices.count > 1 else { continue }
            let lineCounts = indices.map { min(4, max(1, labels[$0].text.split(whereSeparator: \.isNewline).count)) }
            let heights = lineCounts.map { Double($0 * 10 + 4) }
            let extent = max(1, min(width * 0.66, height * 0.86), heights.reduce(0, +))
            var floor = 0.0
            for (i, index) in indices.enumerated() {
                let half = heights[i] / (2 * extent)
                labels[index].y = max(labels[index].y, floor + half)
                floor = labels[index].y + half
            }
            var ceiling = 1.0
            for (i, index) in indices.enumerated().reversed() {
                let half = heights[i] / (2 * extent)
                labels[index].y = min(labels[index].y, ceiling - half)
                ceiling = labels[index].y - half
            }
        }
        return labels
    }

    public var radarMaximum: Double {
        let maximum = series.flatMap(\.values).max() ?? 0
        guard maximum > 0, maximum.isFinite else { return 1 }
        let rough = maximum / 5
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1.0, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= rough } ?? rough
        let top = ceil(maximum / step) * step
        return top.isFinite ? top : maximum
    }
}

extension DrawingObjectReader {
    static func tickLabels(_ ticks: [Double], axis: XMLElement?) -> [String] {
        guard let pattern = axis?.firstChild(named: "numFmt")?.attribute("formatCode"),
              pattern.contains("0") || pattern.contains("#") else { return [] }
        return ticks.map { labelNumber($0, format: pattern) }
    }

    private static func labelNumber(_ value: Double, format: String?, percentage: Bool = false) -> String {
        let sections = format?.split(separator: ";", omittingEmptySubsequences: false) ?? []
        let negative = value < 0 && sections.count > 1 && !sections[1].isEmpty
        let pattern = negative ? sections[1] : sections.first ?? ""
        let percent = percentage || pattern.contains("%")
        let scaled = percent ? value * 100 : value
        guard scaled.isFinite else { return "" }
        let suffix = percent ? "%" : ""
        if pattern.contains("0") || pattern.contains("#") {
            let places = pattern.firstIndex(of: ".").map { pattern[pattern.index(after: $0)...].prefix { $0 == "0" || $0 == "#" } } ?? ""
            let precision = min(10, places.count)
            var text = String(format: "%." + String(precision) + "f", abs(scaled))
            for digit in places.prefix(precision).reversed() {
                guard digit == "#", text.last == "0" else { break }
                text.removeLast()
            }
            if text.last == "." { text.removeLast() }
            if pattern.contains(",") {
                var index = text.firstIndex(of: ".") ?? text.endIndex
                while text.distance(from: text.startIndex, to: index) > 3 {
                    index = text.index(index, offsetBy: -3)
                    text.insert(",", at: index)
                }
            }
            if let currency = pattern.first(where: { "$€£¥".contains($0) }) { text = String(currency) + text }
            text += suffix
            if negative && pattern.contains("(") && pattern.contains(")") { return "(" + text + ")" }
            return scaled < 0 ? "-" + text : text
        }
        return String(format: percentage ? "%.0f" : "%.12g", scaled) + suffix
    }

    static func chartLabels(_ chart: ChartSpec, sources: [XMLElement], groups: [XMLElement?]) -> [ChartSpec.DataLabel] {
        guard chart.kind != .surface else { return [] }
        let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
        guard count > 0 else { return [] }
        let radii = chart.ringRadii
        let radarTop = chart.kind == .radar ? chart.radarMaximum : 1
        var labels: [ChartSpec.DataLabel] = []
        for i in chart.series.indices {
            let series = chart.series[i]
            let kind = series.kind ?? chart.kind
            let round = kind == .pie || kind == .doughnut
            if kind == .pie && i > 0 { continue }
            let source = sources[i]
            let settings = [source.firstChild(named: "dLbls"), groups[i]].compactMap { $0 }
            guard !settings.isEmpty else { continue }
            let values = source.firstChild(named: "val") ?? source.firstChild(named: "yVal")
            var raw = points(in: values)
            if let combined = chart.pieSplit?.combined, combined.isFinite { raw.append(String(combined)) }
            let categories = points(in: source.firstChild(named: "cat") ?? source.firstChild(named: "xVal"))
            let sizes = points(in: source.firstChild(named: "bubbleSize"))
            let format = values.flatMap { descendant("formatCode", in: $0)?.text }
            let overrides = settings.map { list -> [Int: XMLElement] in
                var entries: [Int: XMLElement] = [:]
                for point in list.children(named: "dLbl") {
                    if let j = point.firstChild(named: "idx")?.attribute("val").flatMap(Int.init) { entries[j] = point }
                }
                return entries
            }
            let markers = Dictionary(series.markers.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
            let largest = series.values.reduce(0.0) { max($0, abs($1)) }
            let total = round && largest > 0 ? series.values.reduce(0) { $0 + abs($1) / largest } : 0
            var angle = chart.pieProjection?.angle ?? -Double.pi / 2
            for j in raw.indices {
                guard labels.count < 512 else { return labels }
                guard let value = Double(raw[j]), value.isFinite else { continue }
                let options = overrides.compactMap { $0[j] } + settings
                func property(_ name: String) -> XMLElement? {
                    for level in options {
                        if let child = level.firstChild(named: name) { return child }
                    }
                    return nil
                }
                func enabled(_ name: String) -> Bool {
                    guard let element = property(name) else { return false }
                    return !["0", "false", "off"].contains(element.attribute("val") ?? "1")
                }
                let position = property("dLblPos")?.attribute("val")
                let fraction = total > 0 ? abs(value) / largest / total : 0
                let middle = angle + fraction * .pi
                angle += fraction * 2 * .pi
                if enabled("delete") { continue }
                let numberFormat = property("numFmt")?.attribute("formatCode")
                var parts: [String] = []
                if let text = property("tx") {
                    let runs = descendants("t", in: text)
                    parts = [(runs.isEmpty ? descendants("v", in: text) : runs).map(\.text).joined()]
                } else {
                    if enabled("showSerName") { parts.append(series.name) }
                    if enabled("showCatName") {
                        if categories.indices.contains(j) { parts.append(categories[j]) }
                        else if chart.categories.indices.contains(j) { parts.append(chart.categories[j]) }
                    }
                    if enabled("showVal") { parts.append(labelNumber(value, format: numberFormat ?? format)) }
                    if round && enabled("showPercent") {
                        parts.append(labelNumber(fraction, format: numberFormat, percentage: true))
                    }
                    if enabled("showBubbleSize"), sizes.indices.contains(j) { parts.append(sizes[j]) }
                }
                let separator = property("separator")?.text ?? ", "
                let text = parts.filter { !$0.isEmpty }.joined(separator: separator)
                guard !text.isEmpty else { continue }
                var x = chart.categoryPosition(j, count: count, offset: series.barOffset), y = 0.0
                var dx = 0, dy = 0
                var anchor: [Double]?
                let manual = property("layout")?.firstChild(named: "manualLayout")
                let outside = round && chart.pieSplit == nil && position == "outEnd"
                if let split = chart.pieSplit {
                    guard let center = split.centers[j] else { continue }
                    x = center[0]
                    y = center[1]
                } else if round {
                    guard fraction > 0 else { continue }
                    let low = radii.isEmpty ? 0 : radii[i]
                    let high = radii.isEmpty ? 1 : radii[i + 1]
                    let distance = position == "outEnd" ? high * 1.08 : position == "inEnd" ? high * 0.85 :
                        (low == 0 ? 0.62 : (low + high) / 2)
                    let projection = chart.pieProjection ?? ChartSpec.PieProjection()
                    let gap = projection.ringGaps.isEmpty ? 0 : projection.ringGaps[i]
                    let point = projection.point(middle, distance: distance + gap, offset: series.pieOffset(j), middle: middle)
                    anchor = projection.point(middle, distance: high + gap, offset: series.pieOffset(j), middle: middle)
                    if outside {
                        dx = cos(middle) < 0 ? -1 : 1
                        x = dx < 0 ? -0.02 : 1.02
                    } else { x = point[0] }
                    y = point[1]
                } else if kind == .bubble || kind == .scatter {
                    guard let marker = markers[j] else { continue }
                    x = marker.x
                    y = 1 - marker.y
                    if position == nil && kind == .scatter { dy = -1 }
                } else if kind == .radar {
                    let a = Double(j) / Double(count) * 2 * .pi
                    x = 0.5 + sin(a) * max(0, value) / radarTop / 2
                    y = 0.5 - cos(a) * max(0, value) / radarTop / 2
                    if position == nil { dy = -1 }
                } else {
                    guard series.spans.indices.contains(j) else { continue }
                    let span = series.spans[j]
                    y = 1 - span[1]
                    if kind == .column || kind == .bar {
                        let direction = span[1] >= span[0] ? 1 : -1
                        switch position ?? (chart.isStacked ? "ctr" : "outEnd") {
                        case "ctr": y = 1 - (span[0] + span[1]) / 2
                        case "inBase": y = 1 - span[0]; dy = -direction
                        case "inEnd": dy = direction
                        default: dy = -direction
                        }
                        if chart.kind == .bar { (x, y, dx, dy) = (1 - y, x, -dy, 0) }
                    } else if position == nil { dy = -1 }
                }
                switch position {
                case "t": dy = -1
                case "b": dy = 1
                case "l": dx = -1
                case "r": dx = 1
                default: break
                }
                var label = ChartSpec.DataLabel(text: String(text.prefix(160)), x: x, y: y, dx: dx, dy: dy)
                label.seriesIndex = i
                label.outside = outside
                func adjustment(_ axis: String) -> (Double, Bool) {
                    guard let value = manual?.firstChild(named: axis)?.attribute("val").flatMap(Double.init),
                          (-1...1).contains(value) else { return (0, false) }
                    return (value, manual?.firstChild(named: axis + "Mode")?.attribute("val") == "edge")
                }
                (label.shiftX, label.edgeX) = adjustment("x")
                (label.shiftY, label.edgeY) = adjustment("y")
                if enabled("showLeaderLines"), outside || manual != nil {
                    let line = property("leaderLines")?.firstDescendant(atPath: "spPr/ln")
                    let width = line?.attribute("w").flatMap(Double.init) ?? 9525
                    if line?.firstChild(named: "noFill") == nil, width.isFinite, width > 0 {
                        label.leader = .init(x: anchor?[0] ?? x, y: anchor?[1] ?? y,
                                             color: color(in: line?.firstChild(named: "solidFill")) ?? "666666",
                                             width: min(10, width / 12700))
                    }
                }
                labels.append(label)
            }
        }
        return labels
    }
}
