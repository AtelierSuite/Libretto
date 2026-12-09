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
