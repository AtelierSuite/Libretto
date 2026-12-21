import Foundation
#if canImport(CoreText)
import CoreText
#endif

/// Which script a character is set in the font of, and which fonts are for East Asian text.
public enum FontScripts: Sendable {
    /// Whether a character is one Word sets in a run's East Asian font.
    public static func isEastAsian(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF, 0x2E80...0x2FDF, 0x2FF0...0x4DBF, 0x4E00...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF,
             0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x1B000...0x1B16F, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    public static func hasEastAsian(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isEastAsian)
    }

    public static func isComplex(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0x0900...0x0FFF, 0x1000...0x109F, 0x1780...0x17FF, 0x1800...0x18AF,
             0x1900...0x1C7F, 0xA800...0xA8FF, 0xA980...0xA9FF, 0xAA00...0xAA7F, 0xABC0...0xABFF,
             0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10D00...0x10D3F, 0x11000...0x11FFF,
             0x1E900...0x1E95F, 0x1EE00...0x1EEFF:
            return true
        default: return false
        }
    }

    public struct Face: Hashable, Sendable {
        public var family: String?
        var size: Int?
        var bold: Bool?
        var italic: Bool?

        public func applying(to original: RunStyle) -> RunStyle {
            var style = original
            if let family { style.fontName = family }
            if let size { style.fontSize = size }
            if let bold { style.isBold = bold }
            if let italic { style.isItalic = italic }
            return style
        }
    }

    public static func runs(_ text: String, style: RunStyle, styles: StyleSheet) -> [(text: Substring, face: Face)] {
        func resolve(_ name: String?, major: String?, minor: String?) -> String? {
            switch name {
            case RunStyle.majorThemeFont: return major
            case RunStyle.minorThemeFont: return minor
            default: return name
            }
        }
        let east = Face(family: resolve(style.eastAsianFontName, major: styles.majorEastAsianFont, minor: styles.minorEastAsianFont))
        let complex = Face(
            family: resolve(style.complexScriptFontName, major: styles.majorComplexScriptFont, minor: styles.minorComplexScriptFont),
            size: style.complexScriptSize == style.fontSize ? nil : style.complexScriptSize,
            bold: style.complexScriptBold == style.isBold ? nil : style.complexScriptBold,
            italic: style.complexScriptItalic == style.isItalic ? nil : style.complexScriptItalic
        )
        let plain = Face()
        guard east != plain || complex != plain else { return [] }
        var runs: [(Substring, Face)] = []
        var start = text.startIndex
        var current = plain
        for index in text.indices {
            let character = text[index]
            guard let scalar = character.unicodeScalars.first, !character.isWhitespace else { continue }
            let face = isEastAsian(scalar) ? east : isComplex(scalar) ? complex : plain
            if face == current { continue }
            if index > start { runs.append((text[start..<index], current)) }
            current = face
            start = index
        }
        if runs.isEmpty && current == plain { return [] }
        runs.append((text[start...], current))
        return runs
    }

    private static let eastAsianNames = [
        "mincho", "gothic", "hiragino", "meiryo", "yu ", "yugo", "yumin", "kaku", "maru", "osaka", "klee", "tsukushi",
        "simsun", "simhei", "nsimsun", "fangsong", "kaiti", "yahei", "dengxian", "pingfang", "songti", "heiti", "stsong",
        "stkaiti", "stheiti", "mingliu", "jhenghei", "malgun", "batang", "gulim", "dotum", "gungsuh", "apple sd",
        "cjk", "source han", "noto sans jp", "noto serif jp", "noto sans sc", "noto sans tc", "noto sans kr",
        "biz ud", "ud digi",
    ]

    /// Whether a font is one for Chinese, Japanese or Korean text: by what it holds where
    /// that can be asked, and by its name otherwise.
    public static func coversEastAsian(_ family: String) -> Bool {
        if hasEastAsian(family) { return true }
        #if canImport(CoreText)
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        if let found = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, nil),
           let name = CTFontDescriptorCopyAttribute(found, kCTFontFamilyNameAttribute) as? String,
           name.caseInsensitiveCompare(family) == .orderedSame,
           let characters = CTFontDescriptorCopyAttribute(found, kCTFontCharacterSetAttribute) as? CharacterSet {
            return ["\u{3042}", "\u{4E2D}", "\u{D55C}"].contains { characters.contains($0) }
        }
        #endif
        let lowered = family.lowercased()
        return eastAsianNames.contains { lowered.contains($0) }
    }
}
