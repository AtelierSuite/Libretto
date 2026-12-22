import Foundation

extension ChartSpec {
    public struct PieFace: Equatable, Hashable, Sendable {
        public let ring, index: Int
        public let shade: Double
        public let points: [Double]
    }

    struct PieProjection: Equatable, Hashable, Sendable {
        var angle = -Double.pi / 2
        var tilt = 1.0
        var depth = 0.0
        var radius = 0.5
        var ringGaps: [Double] = []

        func point(_ angle: Double, distance: Double, offset: Double, middle: Double) -> [Double] {
            [0.5 + radius * (cos(angle) * distance + cos(middle) * offset),
             0.5 - depth / 2 + radius * tilt * (sin(angle) * distance + sin(middle) * offset)]
        }
    }

    public static let pieShading = ShapeGradient(stops: [
        .init(position: 0, colorHex: "000000", alpha: 0.46),
        .init(position: 0.35, colorHex: "000000", alpha: 0.12),
        .init(position: 1, colorHex: "000000", alpha: 0.5),
    ], kind: .linear(angle: 0, scaled: false))

    public var pieFaces: [PieFace] {
        if let pieSplit { return pieSplit.faces }
        guard let projection = pieProjection else { return [] }
        let radii = ringRadii
        var tops: [PieFace] = []
        var sides: [(Double, PieFace)] = []
        for ring in series.indices where ring == 0 || !radii.isEmpty {
            let values = series[ring].values
            let largest = values.reduce(0.0) { max($0, abs($1)) }
            guard largest > 0, values.allSatisfy(\.isFinite) else { continue }
            let total = values.reduce(0) { $0 + abs($1) / largest }
            let gap = projection.ringGaps.indices.contains(ring) ? projection.ringGaps[ring] : 0
            let inner = radii.isEmpty ? 0 : radii[ring] + gap
            let outer = radii.isEmpty ? 1 : radii[ring + 1] + gap
            var angle = projection.angle
            for (index, value) in values.enumerated() where value != 0 {
                let sweep = abs(value) / largest / total * 2 * .pi
                guard sweep > 0 else { continue }
                let middle = angle + sweep / 2
                let offset = series[ring].pieOffset(index)
                func point(_ a: Double, _ r: Double) -> [Double] {
                    projection.point(a, distance: r, offset: offset, middle: middle)
                }
                func wall(_ a: [Double], _ b: [Double], shade: Double) {
                    let points = a + b + [b[0], b[1] + projection.depth, a[0], a[1] + projection.depth]
                    sides.append((a[1] + b[1], PieFace(ring: ring, index: index, shade: shade, points: points)))
                }
                let steps = max(1, Int(ceil(sweep * 100 / .pi)))
                let angles = (0...steps).map { angle + sweep * Double($0) / Double(steps) }
                var points = angles.flatMap { point($0, outer) }
                if inner > 0 { points += angles.reversed().flatMap { point($0, inner) } }
                else if sweep < 2 * .pi { points += point(angle, 0) }
                tops.append(PieFace(ring: ring, index: index, shade: 0, points: points))
                if projection.depth > 0 {
                    let turn = 2 * Double.pi
                    let base = floor(angle / turn) * turn
                    for start in [base, base + turn] {
                        let low = max(angle, start), high = min(angle + sweep, start + .pi)
                        guard high > low else { continue }
                        let arc = ([low] + angles.filter { $0 > low && $0 < high } + [high]).map { point($0, outer) }
                        let bottom = arc.reversed().flatMap { [$0[0], $0[1] + projection.depth] }
                        let face = PieFace(ring: ring, index: index, shade: 0.3, points: arc.flatMap { $0 } + bottom)
                        sides.append((2 * point((low + high) / 2, outer)[1], face))
                    }
                    if sweep < 2 * .pi {
                        if cos(angle) < 0 { wall(point(angle, 0), point(angle, outer), shade: 0.4) }
                        if cos(angle + sweep) > 0 { wall(point(angle + sweep, 0), point(angle + sweep, outer), shade: 0.4) }
                    }
                }
                angle += sweep
            }
        }
        return sides.sorted { $0.0 < $1.0 }.map { $0.1 } + tops
    }
}

extension DrawingObjectReader {
    static func projectPie(_ chart: inout ChartSpec, group: XMLElement, view: XMLElement?) {
        func number(_ element: XMLElement?, _ name: String) -> Double? {
            guard let raw = element?.firstChild(named: name)?.attribute("val"),
                  let value = Double(raw.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), value.isFinite else { return nil }
            return value
        }
        let threeD = group.name == "pie3DChart"
        let rotation = number(threeD ? view : group, threeD ? "rotY" : "firstSliceAng") ?? 0
        var offset = 0.0
        var negative = false
        var projection = ChartSpec.PieProjection()
        for (ring, source) in group.children(named: "ser").enumerated() where chart.series.indices.contains(ring) {
            func explosion(_ element: XMLElement) -> Double? {
                number(element, "explosion").map { min(400, max(0, $0)) / 100 }
            }
            chart.series[ring].explosion = explosion(source) ?? 0
            for point in source.children(named: "dPt") {
                guard let index = point.firstChild(named: "idx")?.attribute("val").flatMap(Int.init),
                      chart.series[ring].values.indices.contains(index), let distance = explosion(point) else { continue }
                chart.series[ring].explosions[index] = distance
            }
            if chart.kind == .pie && ring > 0 { break }
            negative = negative || chart.series[ring].values.contains { $0 < 0 }
            projection.ringGaps.append(offset)
            let maximum = chart.series[ring].values.indices.reduce(0.0) { max($0, chart.series[ring].pieOffset($1)) }
            offset += maximum
        }
        if group.name == "ofPieChart", let series = chart.series.first, let split = splitPie(series, group: group) {
            chart.pieSplit = split
            return
        }
        guard threeD || rotation != 0 || offset > 0 || negative else { return }
        projection.angle += rotation.truncatingRemainder(dividingBy: 360) * .pi / 180
        projection.radius /= 1 + offset
        if threeD {
            let elevation = min(90, max(0, number(view, "rotX") ?? 30)) * .pi / 180
            projection.tilt = sin(elevation)
            let height = min(500, max(5, number(view, "hPercent") ?? 100)) / 100
            projection.depth = elevation >= .pi / 2 ? 0 : min(0.45, 0.32 * projection.radius * cos(elevation) * height)
            let scale = max(1, projection.tilt + projection.depth)
            projection.radius /= scale
            projection.depth /= scale
        }
        chart.pieProjection = projection
    }
}

extension ChartSpec {
    public struct PieSplit: Equatable, Hashable, Sendable {
        public let aspect: Double
        public let lines: [[Double]]
        public let color: String
        public let lineWidth: Double
        let faces: [PieFace]
        let centers: [Int: [Double]]
        let combined: Double
    }
}

extension DrawingObjectReader {
    static func splitPie(_ series: ChartSpec.Series, group: XMLElement) -> ChartSpec.PieSplit? {
        func value(_ name: String) -> Double? {
            guard let raw = group.firstChild(named: name)?.attribute("val"),
                  let number = Double(raw.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), number.isFinite else { return nil }
            return number
        }
        let values = series.values.map(abs)
        guard values.count > 1, let largest = values.max(), largest > 0 else { return nil }
        let weights = values.map { $0 / largest }
        let total = weights.reduce(0, +)
        let position = value("splitPos")
        let selected: Set<Int>
        switch group.firstChild(named: "splitType")?.attribute("val") {
        case "cust":
            let points = group.firstChild(named: "custSplit")?.children(named: "secondPiePt") ?? []
            selected = Set(points.compactMap { $0.attribute("val").flatMap(Int.init) })
        case "percent":
            guard let position, (0...100).contains(position) else { return nil }
            selected = Set(weights.indices.filter { weights[$0] / total * 100 < position })
        case "val":
            guard let position else { return nil }
            selected = Set(values.indices.filter { values[$0] < position })
        case "pos":
            guard let position, (0...32000).contains(position), position.rounded() == position else { return nil }
            selected = Set(values.indices.suffix(Int(position)))
        default:
            selected = Set(values.indices.suffix(max(1, (values.count + 1) / 3)))
        }
        let primary = weights.indices.filter { !selected.contains($0) && weights[$0] > 0 }
        let secondary = weights.indices.filter { selected.contains($0) && weights[$0] > 0 }
        guard !primary.isEmpty, !secondary.isEmpty else { return nil }
        let combined = secondary.reduce(0.0) { $0 + weights[$1] }
        let bar = group.firstChild(named: "ofPieType")?.attribute("val") == "bar"
        let diameter = min(2, max(0.05, (value("secondPieSize") ?? 75) / 100))
        let gap = min(500, max(0, value("gapWidth") ?? 150)) / 400
        let height = max(1, diameter)
        let span = bar ? diameter * 0.45 : diameter
        let width = 1 + gap + span
        let right = width - span / 2
        var faces: [ChartSpec.PieFace] = []
        var centers: [Int: [Double]] = [:]
        let allowance = 1 + values.indices.reduce(0.0) { max($0, series.pieOffset($1)) }
        func wedge(_ index: Int, x: Double, radius available: Double, angle: Double, sweep: Double) {
            let radius = available / allowance
            let middle = angle + sweep / 2
            let offset = min(4, series.pieOffset(index)) * radius
            let cx = x + offset * cos(middle), cy = offset * sin(middle)
            func point(_ a: Double, _ scale: Double) -> [Double] {
                [(cx + radius * scale * cos(a)) / width, 0.5 + (cy + radius * scale * sin(a)) / height]
            }
            let steps = max(2, Int(ceil(sweep * 100 / .pi)))
            var points = (0...steps).flatMap { point(angle + sweep * Double($0) / Double(steps), 1) }
            if sweep < 2 * .pi { points += point(angle, 0) }
            faces.append(.init(ring: 0, index: index, shade: 0, points: points))
            centers[index] = point(middle, sweep >= 2 * .pi ? 0 : 0.63)
        }
        let half = .pi * combined / total
        var angle = half
        for index in primary {
            let sweep = 2 * .pi * weights[index] / total
            wedge(index, x: 0.5, radius: 0.5, angle: angle, sweep: sweep)
            angle += sweep
        }
        wedge(values.count, x: 0.5, radius: 0.5, angle: -half, sweep: 2 * half)
        var fraction = 0.0
        for index in secondary {
            let share = weights[index] / combined
            if bar {
                let x = (width - span) / width
                let bottom = 0.5 + (0.5 - fraction) * diameter / height
                let top = bottom - share * diameter / height
                faces.append(.init(ring: 0, index: index, shade: 0, points: [x, top, 1, top, 1, bottom, x, bottom]))
                centers[index] = [(1 + x) / 2, (top + bottom) / 2]
            } else {
                wedge(index, x: right, radius: diameter / 2, angle: (2 * fraction - 0.5) * .pi, sweep: 2 * .pi * share)
            }
            fraction += share
        }
        let style = group.firstDescendant(atPath: "serLines/spPr/ln")
        let color = color(in: style?.firstChild(named: "solidFill")) ?? "888888"
        let stroke = style?.attribute("w").flatMap(Double.init) ?? 9525
        let lineWidth = stroke.isFinite ? min(10, max(0, stroke / 12700)) : 0.75
        var lines: [[Double]] = []
        if style?.firstChild(named: "noFill") == nil && lineWidth > 0 {
            for sign in [-1.0, 1.0] {
                let endX = bar ? width - span : right
                let endRadius = bar ? diameter / 2 : diameter / (2 * allowance)
                let startX = 0.5 + (cos(half) + series.pieOffset(values.count)) * 0.5 / allowance
                lines.append([startX / width, 0.5 + sign * sin(half) * 0.5 / allowance / height,
                              endX / width, 0.5 + sign * endRadius / height])
            }
        }
        return .init(aspect: width / height, lines: lines, color: color, lineWidth: lineWidth,
                     faces: faces, centers: centers, combined: secondary.reduce(0.0) { $0 + values[$1] })
    }
}
