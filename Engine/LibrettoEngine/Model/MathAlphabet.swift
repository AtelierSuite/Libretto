import Foundation

public struct MathAlphabet: Sendable {
    private let latin: UInt32?
    private let greek: UInt32?
    private let digits: UInt32?
    public let italic: Bool
    public let normal: Bool

    public init(_ run: XMLElement) {
        let properties = run.children(named: "rPr")
        func property(_ name: String) -> String? {
            properties.compactMap { $0.firstChild(named: name).map { $0.attribute("val") ?? "1" } }.first
        }
        let style = property("sty")
        let bold = style == "b" || style == "bi"
        let slanted = style != "b" && style != "p"
        normal = ["nor", "lit"].contains { key in
            guard let value = property(key) else { return false }
            return !["0", "off", "false"].contains(value)
        }
        switch normal ? "normal" : property("scr") ?? "roman" {
        case "normal":
            (latin, greek, digits, italic) = (nil, nil, nil, false)
        case "double-struck":
            (latin, greek, digits, italic) = (0x1D538, nil, 0x1D7D8, false)
        case "script":
            (latin, greek, digits, italic) = (bold ? 0x1D4D0 : 0x1D49C, nil, nil, false)
        case "fraktur":
            (latin, greek, digits, italic) = (bold ? 0x1D56C : 0x1D504, nil, nil, false)
        case "monospace":
            (latin, greek, digits, italic) = (0x1D670, nil, 0x1D7F6, false)
        case "sans-serif":
            latin = bold ? (slanted ? 0x1D63C : 0x1D5D4) : (slanted ? 0x1D608 : 0x1D5A0)
            greek = bold ? (slanted ? 0x1D790 : 0x1D756) : nil
            digits = bold ? 0x1D7EC : 0x1D7E2
            italic = slanted
        default:
            latin = bold ? (slanted ? 0x1D468 : 0x1D400) : nil
            greek = bold ? (slanted ? 0x1D71C : 0x1D6A8) : nil
            digits = bold ? 0x1D7CE : nil
            italic = slanted
        }
    }

    // Unicode keeps the earliest mathematical letters in Letterlike Symbols.
    private static let exceptions: [UInt32: Unicode.Scalar] = [
        0x1D49D: "ℬ", 0x1D4A0: "ℰ", 0x1D4A1: "ℱ", 0x1D4A3: "ℋ", 0x1D4A4: "ℐ", 0x1D4A7: "ℒ",
        0x1D4A8: "ℳ", 0x1D4AD: "ℛ", 0x1D4BA: "ℯ", 0x1D4BC: "ℊ", 0x1D4C4: "ℴ",
        0x1D506: "ℭ", 0x1D50B: "ℌ", 0x1D50C: "ℑ", 0x1D515: "ℜ", 0x1D51D: "ℨ",
        0x1D53A: "ℂ", 0x1D53F: "ℍ", 0x1D545: "ℕ", 0x1D547: "ℙ", 0x1D548: "ℚ", 0x1D549: "ℝ", 0x1D551: "ℤ"
    ]

    private static let greekOffsets = Dictionary(uniqueKeysWithValues:
        "ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡϴΣΤΥΦΧΨΩ∇αβγδεζηθικλμνξοπρςστυφχψω∂ϵϑϰϕϱϖ".unicodeScalars.enumerated().map { ($1, UInt32($0)) })

    public func display(_ text: String) -> String {
        guard latin != nil else { return text }
        var result = ""
        for scalar in text.unicodeScalars {
            let code: UInt32?
            switch scalar.value {
            case 65...90: code = latin.map { $0 + scalar.value - 65 }
            case 97...122: code = latin.map { $0 + scalar.value - 97 + 26 }
            case 48...57: code = digits.map { $0 + scalar.value - 48 }
            default: code = Self.greekOffsets[scalar].flatMap { offset in greek.map { $0 + offset } }
            }
            result.unicodeScalars.append(code.flatMap { Self.exceptions[$0] ?? Unicode.Scalar($0) } ?? scalar)
        }
        return result
    }
}
