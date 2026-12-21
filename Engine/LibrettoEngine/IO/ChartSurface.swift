import Foundation

public struct ChartSurface: Equatable, Hashable, Sendable {
    public struct Mark: Equatable, Hashable, Sendable {
        public let band: Int
        public let points: [Double]
    }

    public struct Label: Equatable, Hashable, Sendable {
        public let x, y: Double
        public let text: String
    }

    public let colors, ranges: [String]
    public private(set) var marks: [Mark] = []
    public private(set) var labels: [Label] = []

    private struct Point {
        let x, y, z: Double

        func crossing(_ other: Point, at level: Double) -> Point {
            let t = (level - z) / (other.z - z)
            return Point(x: x + (other.x - x) * t, y: y + (other.y - y) * t, z: level)
        }
    }

    private static func clip(_ polygon: [Point], at level: Double, above: Bool) -> [Point] {
        guard var previous = polygon.last else { return [] }
        var result: [Point] = []
        for point in polygon {
            if (point.z >= level) != (previous.z >= level) { result.append(point.crossing(previous, at: level)) }
            if (point.z >= level) == above { result.append(point) }
            previous = point
        }
        return result
    }

    init?(chart: ChartSpec, group: XMLElement, axis: XMLElement?, view: XMLElement?, missing: [Set<Int>]) {
        let rows = chart.series.count, columns = chart.series.map(\.values.count).max() ?? 0
        guard rows >= 2, columns >= 2 else { return nil }
        func number(_ node: XMLElement?, _ name: String) -> Double? {
            guard let text = node?.firstChild(named: name)?.attribute("val"),
                  let value = Double(text.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), value.isFinite else { return nil }
            return value
        }
        var minimum = Double.infinity, maximum = -Double.infinity
        for (i, series) in chart.series.enumerated() {
            for (j, v) in series.values.enumerated() where !missing[i].contains(j) {
                minimum = min(minimum, v)
                maximum = max(maximum, v)
            }
        }
        guard minimum.isFinite else { return nil }
        let scaling = axis?.firstChild(named: "scaling")
        let low = number(scaling, "min") ?? min(0, minimum)
        let high = number(scaling, "max") ?? max(0, maximum)
        let scale = max(abs(low), abs(high), Double.leastNormalMagnitude)
        let span = high / scale - low / scale
        let unit = number(axis, "majorUnit") ?? 0
        let intervals = unit > 0 ? span / (unit / scale) : 5
        let count = span > 0 ? Int(min(16, max(1, intervals.rounded(.up)))) : 1
        let step = intervals > 0 && intervals <= 16 ? 1 / intervals : 1 / Double(count)
        let boundaries = (0...count).map { min(1, Double($0) * step) }
        var palette = ["4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47"]
        palette = (0..<count).map { palette[$0 % palette.count] }
        for band in group.firstChild(named: "bandFmts")?.children(named: "bandFmt") ?? [] {
            guard let index = band.firstChild(named: "idx")?.attribute("val").flatMap(Int.init),
                  palette.indices.contains(index),
                  let hex = DrawingObjectReader.color(in: band.firstDescendant(atPath: "spPr/solidFill")) else { continue }
            palette[index] = hex
        }
        colors = palette
        let ticks = boundaries.map { String(format: "%.5g", (1 - $0) * low + $0 * high) }
        ranges = (0..<count).map { ticks[$0] + "–" + ticks[$0 + 1] }

        let flat = group.name == "surfaceChart"
        let wire = group.firstChild(named: "wireframe").map { !["0", "false", "off"].contains($0.attribute("val") ?? "1") } ?? false
        let reversed = scaling?.firstChild(named: "orientation")?.attribute("val") == "maxMin"
        let yaw = (number(view, "rotY") ?? 25).truncatingRemainder(dividingBy: 360) * .pi / 180
        let tilt = max(-90, min(90, number(view, "rotX") ?? 25)) * .pi / 180
        let depth = max(0.2, min(3, (number(view, "depthPercent") ?? 100) / 100))
        let height = max(0.2, min(3, (number(view, "hPercent") ?? 75) / 100))
        let c = cos(yaw), s = sin(yaw), ct = cos(tilt), st = sin(tilt)
        let width = abs(c) + depth * abs(s)
        let extent = max(0.001, height * ct + (abs(s) + depth * abs(c)) * abs(st))
        func project(_ p: Point) -> (Double, Double) {
            if flat { return (p.x, 1 - p.y) }
            let x = p.x - 0.5, y = (p.y - 0.5) * depth, z = reversed ? 0.5 - p.z : p.z - 0.5
            return (0.5 + (x * c + y * s) / width, 0.5 - ((y * c - x * s) * st + z * height * ct) / extent)
        }
        func mark(_ points: [Point], _ band: Int) {
            var coordinates: [Double] = []
            for point in points {
                let (x, y) = project(point)
                coordinates.append(x)
                coordinates.append(y)
            }
            marks.append(Mark(band: band, points: coordinates))
        }
        func triangle(_ points: [Point]) {
            for band in 0..<count {
                let level = boundaries[band]
                if wire {
                    guard band > 0 else { continue }
                    var edge: [Point] = []
                    for i in points.indices {
                        let a = points[i], b = points[(i + 1) % 3]
                        if (a.z >= level) != (b.z >= level) {
                            edge.append(a.crossing(b, at: level))
                        }
                    }
                    if edge.count == 2, edge[0].x != edge[1].x || edge[0].y != edge[1].y { mark(edge, band) }
                } else {
                    let base = Self.clip(points, at: level, above: true)
                    guard base.count >= 3 else { continue }
                    let slice = band == count - 1 ? base : Self.clip(base, at: boundaries[band + 1], above: false)
                    if slice.count >= 3 { mark(slice, band) }
                }
            }
        }
        func samples(_ length: Int, limit: Int) -> [Int] {
            let n = min(length - 1, limit)
            return (0...n).map { Int((Double($0) * Double(length - 1) / Double(n)).rounded()) }
        }
        func point(_ i: Int, _ j: Int) -> Point? {
            let values = chart.series[i].values
            guard values.indices.contains(j), !missing[i].contains(j) else { return nil }
            let z = span > 0 ? (values[j] / scale - low / scale) / span : 0
            return Point(x: Double(j) / Double(columns - 1), y: Double(i) / Double(rows - 1), z: min(1, max(0, z)))
        }
        let limit = min(48, Int(sqrt(12_000 / Double(count))))
        let xs = samples(columns, limit: limit), ys = samples(rows, limit: limit)
        let across = flat || s >= 0 ? xs : Array(xs.reversed())
        let back = flat || c >= 0 ? Array(ys.reversed()) : ys
        for (i, next) in zip(back, back.dropFirst()) {
            for (j, right) in zip(across, across.dropFirst()) {
                let corners = [point(i, j), point(i, right), point(next, right), point(next, j)]
                let valid = corners.compactMap { $0 }
                if wire && !flat {
                    for k in corners.indices {
                        if let a = corners[k], let b = corners[(k + 1) % 4] {
                            mark([a, b], boundaries.dropFirst().firstIndex(where: { $0 >= (a.z + b.z) / 2 }).map { $0 - 1 } ?? 0)
                        }
                    }
                } else if valid.count == 4 {
                    triangle([valid[0], valid[1], valid[2]])
                    triangle([valid[0], valid[2], valid[3]])
                } else if valid.count == 3 {
                    triangle(valid)
                }
            }
        }
        for j in samples(columns, limit: 5) where chart.categories.indices.contains(j) {
            let (x, y) = project(Point(x: Double(j) / Double(columns - 1), y: c < 0 && !flat ? 1 : 0, z: reversed ? 1 : 0))
            labels.append(Label(x: x, y: y + 0.06, text: chart.categories[j]))
        }
        for i in samples(rows, limit: 5) where !chart.series[i].name.isEmpty {
            let edge = flat || s >= 0 ? 1.0 : 0.0
            let (x, y) = project(Point(x: edge, y: Double(i) / Double(rows - 1), z: reversed ? 1 : 0))
            labels.append(Label(x: x + (edge == 1 ? 0.07 : -0.07), y: y, text: chart.series[i].name))
        }
    }
}

extension ChartSurface {
    init?(projecting chart: ChartSpec, group: XMLElement, view: XMLElement?, span: Bool) {
        let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
        let samples = chart.series.reduce(0) { $0 + $1.values.count }
        guard count > 0, !chart.series.isEmpty, samples <= 20_000 else { return nil }
        func number(_ node: XMLElement?, _ key: String, _ fallback: Double, _ bounds: ClosedRange<Double>) -> Double {
            guard let text = node?.firstChild(named: key)?.attribute("val"),
                  let value = Double(text.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), bounds.contains(value) else { return fallback }
            return value
        }
        let horizontal = chart.kind == .bar
        let bars = horizontal || chart.kind == .column
        let mode = group.firstChild(named: "grouping")?.attribute("val") ?? (bars ? "clustered" : "standard")
        let layered = mode == "standard" || chart.kind == .line
        let layers = layered ? chart.series.count : 1
        let gap = number(group, "gapDepth", 150, 0...500) / 100
        let depth = number(view, "depthPercent", 100, 20...2000) / 100 * min(0.7, 0.22 * Double(layers))
        let yaw = number(view, "rotY", 20, 0...360) * .pi / 180
        let tilt = number(view, "rotX", 15, -90...90) * .pi / 180
        let rightAngle = !["false", "0", "off"].contains(view?.firstChild(named: "rAngAx")?.attribute("val") ?? "1")
        let perspective = rightAngle ? 0 : number(view, "perspective", 30, 0...240) / 240
        let height = number(view, "hPercent", 100, 5...500) / 100
        typealias XY = (x: Double, y: Double)
        func project(_ x: Double, _ y: Double, _ z: Double) -> XY {
            let u = x - 0.5, v = (y - 0.5) * height, w = (z - 0.5) * depth
            if rightAngle { return (u + w * sin(yaw), v - w * sin(tilt)) }
            let away = w * cos(yaw) - u * sin(yaw)
            let scale = 1 + perspective * (away * cos(tilt) + v * sin(tilt)) / (1 + depth + height)
            return ((u * cos(yaw) + w * sin(yaw)) / scale, (v * cos(tilt) - away * sin(tilt)) / scale)
        }
        var left = Double.infinity, top = left, right = -left, bottom = right
        for x in [0.0, 1.0] {
            for y in [0.0, 1.0] {
                for z in [0.0, 1.0] {
                    let p = project(x, y, z)
                    left = min(left, p.x); right = max(right, p.x)
                    top = min(top, p.y); bottom = max(bottom, p.y)
                }
            }
        }
        func point(_ p: XY, _ z: Double) -> XY {
            let q = project(p.x, p.y, z)
            return ((q.x - left) / max(0.001, right - left), (q.y - top) / max(0.001, bottom - top))
        }
        func position(_ category: Double, _ value: Double) -> XY {
            horizontal ? (value, category) : (category, 1 - value)
        }
        let palette = ["4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "264478", "9E480E"]
        var inks = chart.series.enumerated().map { $1.colorHex ?? palette[$0 % palette.count] }
        var indices: [String: Int] = [:]
        func ink(_ hex: String, _ shade: Double = 1) -> Int {
            let key = hex + String(shade)
            if let i = indices[key] { return i }
            let rgb = UInt32(hex, radix: 16) ?? 0x4472C4
            let color = [16, 8, 0].map { shift in
                let c = Double((rgb >> shift) & 255)
                return String(format: "%02X", Int((shade > 1 ? c + (255 - c) * (shade - 1) : c * shade).rounded()))
            }.joined()
            indices[key] = inks.count
            inks.append(color)
            return inks.count - 1
        }
        var faces: [Mark] = []
        func draw(_ band: Int, _ vertices: [XY]) {
            faces.append(Mark(band: band, points: vertices.flatMap { [$0.x, $0.y] }))
        }
        let reverse = !rightAngle && cos(yaw) < 0
        let far = reverse ? 0.0 : 1.0
        let grid = ink("D9DEE6")
        for (i, level) in chart.yTickPositions.enumerated() where chart.yTicks.indices.contains(i) {
            let a = position(0, level), b = position(1, level)
            draw(grid, [point(a, far), point(b, far)])
            let anchor = point(a, 1 - far)
            draw(grid, [anchor, point(a, far)])
            let text = chart.yTickLabels.indices.contains(i) ? chart.yTickLabels[i] :
                (chart.percentAxis ? String(format: "%.4g%%", chart.yTicks[i] * 100) : String(format: "%.5g", chart.yTicks[i]))
            let tick = horizontal && tilt > 0 ? point(a, far) : anchor
            labels.append(Label(x: tick.x - (horizontal ? 0 : 0.055), y: tick.y - (horizontal ? 0.06 : 0), text: text))
        }
        if chart.categoryLabelInterval > 0 {
            let step = max(chart.categoryLabelInterval, (count + 9) / 10)
            for j in stride(from: 0, to: chart.categories.count, by: step) {
                let t = chart.categoryPosition(j, count: count)
                let p = point(horizontal ? (0, t) : (t, 1), 1 - far)
                labels.append(Label(x: p.x - (horizontal ? 0.055 : 0), y: p.y + (horizontal ? 0 : 0.065), text: chart.categories[j]))
            }
        }
        func planes(_ i: Int) -> (near: Double, back: Double) {
            let middle = (Double(layered ? i : 0) + 0.5) / Double(layers)
            let radius = (reverse ? -0.5 : 0.5) / (1 + gap) / Double(layers)
            return (middle - radius, middle + radius)
        }
        let defaultShape = group.firstChild(named: "shape")?.attribute("val") ?? "box"
        let shapes = group.children(named: "ser").map { $0.firstChild(named: "shape")?.attribute("val") ?? defaultShape }
        let baseline = chart.series.lazy.compactMap { $0.spans.first?.first }.first ?? 0
        var above: [Int: Double] = [:], below: [Int: Double] = [:]
        var tallest = 0.0
        if bars && shapes.contains(where: { $0 != "box" }) {
            for series in chart.series {
                for (j, pair) in series.spans.enumerated() {
                    let length = abs(pair[1] - baseline)
                    if pair[1] < baseline { below[j] = max(below[j] ?? 0, length) }
                    else { above[j] = max(above[j] ?? 0, length) }
                    tallest = max(tallest, length)
                }
            }
        }
        var fronts: [Mark] = []
        for index in chart.series.indices {
            let i = reverse || !layered ? index : chart.series.count - 1 - index
            let series = chart.series[i]
            let (near, back) = planes(i)
            func prism(_ corners: [XY], _ color: String, _ band: Int) {
                let front = corners.map { point($0, near) }
                let rear = corners.map { point($0, back) }
                draw(ink(color, 0.7), rear)
                for k in corners.indices {
                    let next = (k + 1) % corners.count
                    let shade = abs(corners[next].x - corners[k].x) > 0.00001 ? 1.25 : 0.72
                    draw(ink(color, shade), [front[k], rear[k], rear[next], front[next]])
                }
                fronts.append(Mark(band: band, points: front.flatMap { [$0.x, $0.y] }))
            }
            let width = (series.barWidth ?? 0.7) / Double(count) / 2
            let shape = shapes.indices.contains(i) ? shapes[i] : "box"
            let rounded = ["cylinder", "cone", "coneToMax"].contains(shape)
            let tapered = ["pyramid", "pyramidToMax", "cone", "coneToMax"].contains(shape)
            let steps = rounded ? (samples > 500 ? 12 : 32) : 4
            func solid(_ t: Double, _ pair: [Double], _ limit: Double, _ color: String) {
                let middle = (near + back) / 2
                let halfDepth = abs(back - near) / 2
                func vertex(_ angle: Double, _ value: Double) -> XY {
                    let radius = tapered && limit > 0 ? max(0, 1 - abs(value - baseline) / limit) : 1
                    let scale = rounded ? radius : radius * sqrt(2)
                    return point(position(t + width * scale * cos(angle), value), middle + halfDepth * scale * sin(angle))
                }
                func face(_ vertices: [XY], shade: Double) {
                    guard var last = vertices.last else { return }
                    var area = 0.0
                    for vertex in vertices {
                        area += last.x * vertex.y - vertex.x * last.y
                        last = vertex
                    }
                    // A negative or reversed bar flips the winding of each visible face.
                    if pair[1] > pair[0] ? area < -1e-12 : area > 1e-12 {
                        draw(ink(color, shade), vertices)
                    }
                }
                let delta = 2 * Double.pi / Double(steps)
                let start = rounded ? 0 : Double.pi / 4
                var base: [XY] = [], end: [XY] = []
                for k in 0..<steps {
                    let angle = start + Double(k) * delta
                    base.append(vertex(angle, pair[0]))
                    end.append(vertex(angle, pair[1]))
                }
                for k in 0..<steps {
                    let next = (k + 1) % steps
                    let angle = start + (Double(k) + 0.5) * delta
                    let light = -sin(angle) * 0.8 - cos(angle) * 0.6
                    let shade = 0.73 + 0.44 * max(0, light)
                    var vertices = [base[k], base[next], end[next]]
                    if end[next] != end[k] { vertices.append(end[k]) }
                    face(vertices, shade: shade)
                }
                face(base.reversed(), shade: 0.8)
                face(end, shade: 1.25)
            }
            var previous: (t: Double, base: Double, end: Double)?
            for j in series.spans.indices {
                guard !series.missing.contains(j) else {
                    if !span { previous = nil }
                    continue
                }
                let pair = series.spans[j]
                let t = chart.categoryPosition(j, count: count, offset: series.barOffset)
                let color = series.pointColorsHex[j] ?? inks[i]
                let band = series.pointColorsHex[j] == nil ? i : ink(color)
                if bars {
                    guard pair[0] != pair[1] else { continue }
                    if rounded || tapered {
                        var limit = abs(pair[1] - baseline)
                        if shape.hasSuffix("ToMax") { limit = tallest }
                        else if chart.isStacked { limit = (pair[1] < baseline ? below[j] : above[j]) ?? limit }
                        solid(t, pair, limit, color)
                    } else {
                        prism([position(t - width, pair[0]), position(t - width, pair[1]),
                               position(t + width, pair[1]), position(t + width, pair[0])], color, band)
                    }
                } else if let last = previous {
                    let a = position(last.t, last.end), b = position(t, pair[1])
                    if chart.kind == .line {
                        if !series.hideLine {
                            draw(band, [point(a, near), point(a, back), point(b, back), point(b, near)])
                            draw(ink(color, 0.7), [point(a, near), point(b, near)])
                        }
                    } else {
                        prism([position(last.t, last.base), a, b, position(t, pair[0])], color, band)
                    }
                }
                previous = (t, pair[0], pair[1])
            }
            if layered || index == chart.series.count - 1 {
                faces.append(contentsOf: fronts)
                fronts.removeAll(keepingCapacity: true)
            }
        }
        for label in chart.dataLabels {
            let p = point((label.x, label.y), planes(label.seriesIndex).near)
            let x = (label.edgeX ? 0 : p.x + Double(label.dx) * 0.04) + label.shiftX
            let y = (label.edgeY ? 0 : p.y + Double(label.dy) * 0.05) + label.shiftY
            labels.append(Label(x: x, y: y, text: label.text))
        }
        colors = inks
        ranges = chart.series.map(\.name)
        marks = faces
    }
}
