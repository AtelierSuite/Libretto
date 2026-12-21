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
