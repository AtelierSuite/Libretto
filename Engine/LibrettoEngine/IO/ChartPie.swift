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
