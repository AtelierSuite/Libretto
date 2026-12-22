import Foundation

public struct MathGrid {
    public let alignment: [String]
    public let rowGapEm: Double
    public let rowGapPoints: Double
    public let columnGapEm: Double
    public let columnGapPoints: Double
    public let minimumAdvance: Double

    public static func startsAlignment(_ element: XMLElement) -> Bool {
        switch element.name {
        case "r":
            return element.children(named: "rPr").contains { PropertyReader.isOn($0.firstChild(named: "aln")) == true }
        case "box":
            guard let properties = element.firstChild(named: "boxPr") else { return false }
            return PropertyReader.isOn(properties.firstChild(named: "opEmu")) == true
                && PropertyReader.isOn(properties.firstChild(named: "aln")) == true
        default: return false
        }
    }

    public init(_ element: XMLElement) {
        let matrix = element.name == "m"
        let properties = element.firstChild(named: matrix ? "mPr" : "eqArrPr")
        func property(_ key: String) -> String? { properties?.firstChild(named: key)?.attribute("val") }
        func amount(_ key: String) -> Double {
            Double(min(31680, max(0, property(key).flatMap(Int.init) ?? 0)))
        }
        var columns: [String] = []
        let count = element.children(named: "mr").map { $0.children(named: "e").count }.max() ?? 0
        for group in properties?.firstChild(named: "mcs")?.children(named: "mc") ?? [] {
            guard columns.count < count else { break }
            let settings = group.firstChild(named: "mcPr")
            let repeatCount = settings?.firstChild(named: "count")?.attribute("val").flatMap(Int.init) ?? 1
            let value = settings?.firstChild(named: "mcJc")?.attribute("val") ?? "center"
            let align = ["left", "right"].contains(value) ? value : "center"
            columns += Array(repeating: align, count: min(count - columns.count, max(1, repeatCount)))
        }
        alignment = columns
        rowGapPoints = property("rSpRule") == "3" ? amount("rSp") / 20 : 0
        switch property("rSpRule") {
        case "1": rowGapEm = 0.775
        case "2": rowGapEm = 1.35
        case "3": rowGapEm = 0
        case "4": rowGapEm = 0.2 + max(0, amount("rSp") / 2 - 1) * 1.15
        default: rowGapEm = 0.2
        }
        minimumAdvance = matrix ? amount("cSp") / 20 : 0
        columnGapPoints = matrix && property("cGpRule") == "3" ? amount("cGp") / 20 : 0
        switch property("cGpRule") {
        case "1": columnGapEm = 0.9
        case "2": columnGapEm = 1.2
        case "3": columnGapEm = 0
        case "4": columnGapEm = amount("cGp") * 0.3
        default: columnGapEm = matrix ? 0.6 : 0
        }
    }
}
