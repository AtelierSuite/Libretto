import Foundation

struct DrawingGuides {
    private static let radians = Double.pi / 10_800_000
    private var values: [String: Double]

    init(_ geometry: XMLElement, width: Double, height: Double) {
        values = ["l": 0, "t": 0, "r": width, "b": height, "w": width, "h": height,
                  "hc": width / 2, "vc": height / 2, "ss": min(width, height), "ls": max(width, height),
                  "cd2": 10_800_000, "cd4": 5_400_000, "cd8": 2_700_000, "3cd4": 16_200_000,
                  "3cd8": 8_100_000, "5cd8": 13_500_000, "7cd8": 18_900_000]
        for divisor in [2, 3, 4, 5, 6, 8, 10, 12, 16, 20, 32] {
            values["wd\(divisor)"] = width / Double(divisor)
            values["hd\(divisor)"] = height / Double(divisor)
            values["ssd\(divisor)"] = min(width, height) / Double(divisor)
        }
        for list in ["avLst", "gdLst"] {
            for guide in geometry.firstChild(named: list)?.children(named: "gd") ?? [] {
                guard let name = guide.attribute("name"), let formula = guide.attribute("fmla") else { continue }
                values[name] = evaluate(formula)
            }
        }
    }

    func value(_ raw: String?) -> Double? {
        guard let raw, let number = values[raw] ?? Double(raw), number.isFinite, abs(number) <= 1e16 else { return nil }
        return number
    }

    private func evaluate(_ formula: String) -> Double? {
        let parts = formula.split(whereSeparator: \.isWhitespace)
        guard let op = parts.first, parts.count <= 4 else { return nil }
        let args = parts.dropFirst().compactMap { value(String($0)) }
        guard args.count == parts.count - 1 else { return nil }
        switch (op, args.count) {
        case ("val", 1): return args[0]
        case ("abs", 1): return abs(args[0])
        case ("sqrt", 1): return sqrt(args[0])
        case ("min", 2): return min(args[0], args[1])
        case ("max", 2): return max(args[0], args[1])
        case ("at2", 2): return atan2(args[1], args[0]) / Self.radians
        case ("cos", 2): return args[0] * cos(args[1] * Self.radians)
        case ("sin", 2): return args[0] * sin(args[1] * Self.radians)
        case ("tan", 2): return args[0] * tan(args[1] * Self.radians)
        case ("cat2", 3): return args[0] * cos(atan2(args[2], args[1]))
        case ("sat2", 3): return args[0] * sin(atan2(args[2], args[1]))
        case ("+-", 3): return args[0] + args[1] - args[2]
        case ("*/", 3): return args[0] * args[1] / args[2]
        case ("+/", 3): return (args[0] + args[1]) / args[2]
        case ("?:", 3): return args[0] > 0 ? args[1] : args[2]
        case ("mod", 3): return hypot(hypot(args[0], args[1]), args[2])
        case ("pin", 3): return max(args[0], min(args[1], args[2]))
        default: return nil
        }
    }

    func arc(_ command: XMLElement, from point: ShapePoint, width: Double, height: Double) -> [ShapeOutline.Element]? {
        guard let rx = value(command.attribute("wR")), let ry = value(command.attribute("hR")),
              let start = value(command.attribute("stAng")), let sweep = value(command.attribute("swAng")),
              rx > 0, ry > 0, rx / width <= 1000, ry / height <= 1000,
              abs(start) <= 21_600_000, abs(sweep) <= 21_600_000 else { return nil }
        if sweep == 0 { return [] }
        // DrawingML angles measure the ray from the centre, not the ellipse parameter.
        func parameter(_ angle: Double) -> Double {
            let theta = angle * Self.radians
            let phase = atan2(rx * sin(theta), ry * cos(theta))
            let turn = 2 * Double.pi
            return phase + turn * ((theta - phase) / turn).rounded()
        }
        let first = parameter(start), delta = parameter(start + sweep) - first
        let count = max(1, Int(ceil(abs(delta) / (.pi / 4))))
        let step = delta / Double(count), factor = 4 / 3 * tan(step / 4)
        let x = rx / width, y = ry / height
        let cx = point.x - x * cos(first), cy = point.y - y * sin(first)
        func location(_ phase: Double, _ tangent: Double = 0) -> ShapePoint {
            ShapePoint(x: cx + x * (cos(phase) - tangent * sin(phase)),
                       y: cy + y * (sin(phase) + tangent * cos(phase)))
        }
        var curves: [ShapeOutline.Element] = []
        for index in 0..<count {
            let a = first + Double(index) * step, b = a + step
            let end = abs(sweep) == 21_600_000 && index == count - 1 ? point : location(b)
            guard abs(end.x) <= 1000, abs(end.y) <= 1000 else { return nil }
            curves.append(.curve(end, control1: location(a, factor), control2: location(b, -factor)))
        }
        return curves
    }
}
