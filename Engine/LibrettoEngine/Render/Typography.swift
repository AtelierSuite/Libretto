#if canImport(UIKit) || canImport(AppKit)
import SwiftUI
import CoreText
import CoreImage
#if canImport(SwiftDraw)
import SwiftDraw
#endif
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Everything resolving the model into fonts, colours and paragraph styles needs.
public struct RenderContext: Sendable {
    public var styles: StyleSheet
    public var numbering: NumberingDefinitions
    public var fieldProperties: [String: String] = [:]
    public var package: DocumentPackage
    public var scheme: ColorScheme
    /// Points.
    public var pageSetup: PageSetup
    public var contentWidth: CGFloat
    public var contentHeight: CGFloat
    public var images: ImageStore
    /// Six-digit RGB of what the text sits on, such as a shaded table cell,
    /// so its colour adapts against that rather than the page.
    public var backgroundHex: String?
    /// Each note reference's number, by `kind:id`.
    public var noteNumbers: [String: String] = [:]
    /// Points between the tab stops past a paragraph's own.
    public var defaultTabInterval: CGFloat = 36
    /// Whether hidden text is shown, dotted underneath, rather than left off the page.
    public var showsHiddenText = false
    /// Points between the lines of the document grid the text is laid on, if it is laid on one.
    public var linePitch: CGFloat?

    public init(document: WordDocument, scheme: ColorScheme, images: ImageStore) {
        styles = document.styles
        numbering = document.numbering
        fieldProperties = document.fieldProperties
        package = document.package
        self.scheme = scheme
        pageSetup = document.pageSetup
        contentWidth = document.pageSetup.contentWidth
        contentHeight = document.pageSetup.contentHeight
        self.images = images
        noteNumbers = NoteNumbering.numbers(in: document)
        defaultTabInterval = CGFloat(document.defaultTabStop) / 20
        linePitch = document.pageSetup.linePitch.map { CGFloat($0) / 20 }
    }

    public var defaultTextColor: PlatformColor { scheme == .dark ? .white : .black }
}

/// Decoded pictures, kept across re-renders so editing does not decode them again.
public final class ImageStore: @unchecked Sendable {
    private let lock = NSLock()
    private var images: [String: PlatformImage] = [:]

    public init() {}

    public func image(forRelationship id: String, in package: DocumentPackage) -> PlatformImage? {
        lock.lock()
        defer { lock.unlock() }
        // Each part numbers its relationships for itself.
        let key = package.documentPath + "|" + id
        if let cached = images[key] { return cached }
        guard let data = package.data(forRelationship: id) else { return nil }
        #if canImport(SwiftDraw)
        if package.relationships[id]?.target.lowercased().hasSuffix(".svg") == true {
            guard data.count <= 16 * 1024 * 1024, let svg = SwiftDraw.SVG(data: data),
                  svg.size.width.isFinite, svg.size.height.isFinite, svg.size.width > 0, svg.size.height > 0 else { return nil }
            let scale = min(4, 4096 / max(svg.size.width, svg.size.height))
            #if canImport(UIKit)
            let rendered = svg.rasterize(scale: scale)
            #else
            let rendered = svg.rasterize(with: svg.size, scale: scale)
            #endif
            images[key] = rendered
            return rendered
        }
        #endif
        guard let image = PlatformImage(data: data) else { return nil }
        images[key] = image
        return image
    }

    private var equations: [String: (image: PlatformImage, descent: CGFloat)] = [:]

    /// An equation drawn at a size, in a colour.
    public func equation(_ xml: String, fontSize: CGFloat, color: PlatformColor, maxWidth: CGFloat = .infinity,
                         defaults: StyleSheet.MathDefaults = .init()) -> (image: PlatformImage, descent: CGFloat)? {
        let key = "\(defaults.hashValue):\(maxWidth):\(xml.hashValue):\(fontSize):\(color.hashValue)"
        lock.lock()
        if let cached = equations[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let drawn = MathRenderer.image(forXML: xml, fontSize: fontSize, color: color, maxWidth: maxWidth, defaults: defaults) else { return nil }
        lock.lock()
        equations[key] = drawn
        lock.unlock()
        return drawn
    }

    /// A picture with what its crop cuts off taken away, or a shape, chart or diagram, drawn in a colour scheme.
    public func image(for picture: InlineImage, in package: DocumentPackage, scheme: ColorScheme = .light) -> PlatformImage? {
        if let object = picture.object {
            let key = "object:\(object.hashValue):\(Int(picture.width))x\(Int(picture.height)):\(scheme)"
            lock.lock()
            if let cached = images[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let drawn = ObjectRenderer.image(for: object, size: CGSize(width: picture.width, height: picture.height), scheme: scheme)
            lock.lock()
            images[key] = drawn
            lock.unlock()
            return drawn
        }
        var picture = picture
        if let id = picture.svgRelationshipID, let vector = image(forRelationship: id, in: package),
           vector.size.width > 0, vector.size.height > 0, picture.crop.isEmpty || vector.cgImage != nil {
            picture.relationshipID = id
        }
        let decorated = picture.pictureStyle != nil || picture.softEdge > 0
        guard decorated || picture.colorMatrix != nil || picture.rotation.truncatingRemainder(dividingBy: 360) != 0 || picture.flipsHorizontally || picture.flipsVertically else {
            return croppedImage(for: picture, in: package)
        }
        let key = "\(package.documentPath)|\(picture.relationshipID)#\(picture.pictureStyle.hashValue)#\(picture.softEdge)#\(picture.crop)#\(picture.colorMatrix ?? [])#\(picture.width)x\(picture.height)#\(picture.rotation),\(picture.flipsHorizontally),\(picture.flipsVertically)"
        lock.lock()
        if let cached = images[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard var source = croppedImage(for: picture, in: package) else { return nil }
        if let matrix = picture.colorMatrix, let adjusted = Self.adjusted(source, matrix: matrix) {
            source = adjusted
        }
        if !decorated && picture.rotation == 0 && !picture.flipsHorizontally && !picture.flipsVertically {
            lock.lock()
            images[key] = source
            lock.unlock()
            return source
        }
        let size = CGSize(width: picture.width, height: picture.height)
        let angle = picture.rotation * .pi / 180
        // Turned about its centre, and made smaller if need be so all of it stays inside its frame.
        let turned = CGRect(origin: .zero, size: size).applying(CGAffineTransform(rotationAngle: angle)).size
        let fit = min(1, size.width / max(turned.width, 1), size.height / max(turned.height, 1))
        let past = ObjectRenderer.pictureOverhang(picture)
        let canvas = past.around(CGRect(origin: .zero, size: size)).size
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0 else { return source }
        let scale = min(1, 2048 / max(canvas.width, canvas.height))
        let target = CGSize(width: max(1, canvas.width * scale), height: max(1, canvas.height * scale))
        let result = PlatformImage.drawn(size: target) { context in
            context.scaleBy(x: scale, y: scale)
            if let style = picture.pictureStyle, let shadow = style.shadow {
                let offset = ObjectRenderer.shadowOffset(shadow, of: style)
                let (base, scale) = ObjectRenderer.baseSpace(offset, ctm: context.ctm)
                let ink = ObjectRenderer.color(shadow.colorHex).withAlphaComponent(shadow.alpha)
                context.setShadow(offset: base, blur: shadow.blur * scale, color: ink.cgColor)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            context.saveGState()
            context.translateBy(x: past.left + size.width / 2, y: past.top + size.height / 2)
            context.rotate(by: angle)
            context.scaleBy(x: (picture.flipsHorizontally ? -1 : 1) * fit, y: (picture.flipsVertically ? -1 : 1) * fit)
            let frame = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            let mask = picture.pictureStyle.flatMap { style -> PlatformBezierPath? in
                if let outline = style.outline { return ObjectRenderer.path(outline, in: frame) }
                return style.geometry == "rect" ? nil : ObjectRenderer.path(style.geometry, in: frame)
            }
            context.saveGState()
            mask?.addClip()
            #if canImport(UIKit)
            source.draw(in: frame)
            #else
            source.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            #endif
            context.restoreGState()
            if let style = picture.pictureStyle, let hex = style.lineHex {
                let width = min(style.lineWidth, min(frame.width, frame.height) / 2)
                context.setLineWidth(width)
                context.setStrokeColor(ObjectRenderer.color(hex).withAlphaComponent(style.lineAlpha).cgColor)
                if let dashes = style.lineDashes { context.setLineDash(phase: 0, lengths: dashes.map { $0 * width }) }
                if mask != nil {
                    ObjectRenderer.outlinePath(style, in: frame).stroke()
                } else {
                    context.stroke(frame.insetBy(dx: width / 2, dy: width / 2))
                }
            }
            if picture.softEdge > 0 {
                Self.soften(frame, radius: picture.softEdge, in: context)
            }
            context.restoreGState()
            if picture.pictureStyle?.shadow != nil { context.endTransparencyLayer() }
        }
        lock.lock()
        images[key] = result
        lock.unlock()
        return result
    }

    private static func soften(_ frame: CGRect, radius: CGFloat, in context: CGContext) {
        let colors = [PlatformColor.clear.cgColor, PlatformColor.black.cgColor] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else { return }
        context.setBlendMode(.destinationIn)
        for _ in 0..<2 {
            context.drawLinearGradient(gradient, start: CGPoint(x: frame.minX, y: 0),
                                       end: CGPoint(x: frame.minX + radius, y: 0), options: [])
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: frame.minY),
                                       end: CGPoint(x: 0, y: frame.minY + radius), options: [])
            context.rotate(by: .pi)
        }
    }

    private static let filterContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    static func blurred(size: CGSize, radius: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
        guard let image = PlatformImage.drawn(size: size, draw).cgImage else { return nil }
        let input = CIImage(cgImage: image)
        let result = input.applyingGaussianBlur(sigma: radius * CGFloat(image.width) / size.width)
        return filterContext.createCGImage(result, from: input.extent)
    }

    private static func adjusted(_ source: PlatformImage, matrix: [Double]) -> PlatformImage? {
        guard let image = source.cgImage, matrix.count == 20 else { return nil }
        func row(_ i: Int) -> CIVector {
            CIVector(x: matrix[i], y: matrix[i + 1], z: matrix[i + 2], w: matrix[i + 3])
        }
        let filtered = CIImage(cgImage: image).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": row(0), "inputGVector": row(5), "inputBVector": row(10), "inputAVector": row(15),
            "inputBiasVector": CIVector(x: matrix[4], y: matrix[9], z: matrix[14], w: matrix[19]),
        ])
        guard let output = filterContext.createCGImage(filtered, from: filtered.extent) else { return nil }
        #if canImport(UIKit)
        return PlatformImage(cgImage: output, scale: source.scale, orientation: source.imageOrientation)
        #else
        return PlatformImage(cgImage: output, size: source.size)
        #endif
    }

    private func croppedImage(for picture: InlineImage, in package: DocumentPackage) -> PlatformImage? {
        guard !picture.crop.isEmpty else { return image(forRelationship: picture.relationshipID, in: package) }
        let crop = picture.crop
        let key = "\(package.documentPath)|\(picture.relationshipID)#\(crop.left),\(crop.top),\(crop.right),\(crop.bottom)"
        lock.lock()
        if let cached = images[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let full = image(forRelationship: picture.relationshipID, in: package), let cgImage = full.cgImage else { return nil }
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let rect = CGRect(
            x: width * crop.left, y: height * crop.top,
            width: max(1, width * (1 - crop.left - crop.right)), height: max(1, height * (1 - crop.top - crop.bottom))
        ).integral
        guard let result = full.cropped(toPixels: rect) else { return full }
        lock.lock()
        images[key] = result
        lock.unlock()
        return result
    }
}

/// A font a document's text is set in that is not installed, and what is drawn in its place.
public struct FontSubstitution: Hashable, Sendable {
    public var requested: String
    /// The installed family drawn instead; `nil` for the system font.
    public var replacement: String?

    public init(requested: String, replacement: String?) {
        self.requested = requested
        self.replacement = replacement
    }
}

extension FontSubstitution {
    /// The font, and what it is shown in, for the notice that says so.
    public var label: String {
        let shownIn = replacement ?? String(localized: "Notice.MissingFonts.SystemFont", bundle: .engine)
        return String(format: String(localized: "Notice.MissingFonts.Item", bundle: .engine), requested, shownIn)
    }
}

public enum Typography: Sendable {
    // MARK: - Runs

    /// The attributes a run of text is drawn with.
    public static func runAttributes(
        _ direct: RunStyle, paragraph: ParagraphProperties, hyperlink: Hyperlink?, revision: Revision? = nil,
        context: RenderContext, fontScale: CGFloat = 1
    ) -> [NSAttributedString.Key: Any] {
        let paragraphStyleID = paragraph.styleID ?? context.styles.defaultParagraphStyleID
        var style = context.styles.resolvedRunStyle(direct, paragraphStyleID: paragraphStyleID)
        if hyperlink != nil, style.colorHex == nil {
            // A link the document gave no colour of its own still reads as one.
            style.colorHex = "0563C1"
            style.underline = style.underline ?? true
        }

        var attributes: [NSAttributedString.Key: Any] = [:]
        let font = self.font(for: style, styles: context.styles, scale: fontScale)
        attributes[.font] = font

        let highlightHex = style.highlight.flatMap { highlightColors[$0] } ?? style.shadingHex
        if let highlightHex {
            attributes[.backgroundColor] = AdaptiveColor.platformColor(hex: highlightHex, for: context.scheme, isText: false)
        }
        let backgroundHex = highlightHex ?? context.backgroundHex
        attributes[.foregroundColor] = AdaptiveColor.platformTextColor(
            hex: style.colorHex ?? (backgroundHex != nil ? "000000" : nil), on: backgroundHex, for: context.scheme
        ) ?? context.defaultTextColor

        if style.underline == true {
            attributes[.underlineStyle] = underline(style.underlineStyle).rawValue
            if style.underlineStyle?.lowercased().contains("wav") == true { attributes[.librettoWavyUnderline] = true }
            if let color = style.underlineColorHex {
                attributes[.underlineColor] = AdaptiveColor.platformTextColor(hex: color, on: backgroundHex, for: context.scheme)
            }
        }
        if let mark = style.emphasis, ["dot", "circle", "comma", "underDot"].contains(mark),
           style.isHidden != true || context.showsHiddenText {
            attributes[.librettoEmphasis] = mark
        }
        if let line = style.characterBorder, line.style != "none", style.isHidden != true || context.showsHiddenText {
            attributes[.librettoCharacterBorder] = line
        }
        if let threshold = style.kerningThreshold, (style.fontSize ?? 22) < threshold { attributes[.kern] = 0 }
        if let fit = style.fitText, style.isHidden != true || context.showsHiddenText {
            attributes[.librettoFitText] = fit
        } else if let scale = style.characterScale, scale != 100 {
            // TextKit stretches letters by the log of the factor.
            attributes[.expansion] = log(Double(scale) / 100)
        }
        if style.isStruckThrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if style.isDoubleStruckThrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.double.rawValue }
        switch style.verticalAlignment {
        case .superscript: attributes[.baselineOffset] = font.pointSize * 0.5
        case .subscript: attributes[.baselineOffset] = -font.pointSize * 0.25
        default: break
        }
        if let position = style.position, position != 0 {
            attributes[.baselineOffset] = (attributes[.baselineOffset] as? CGFloat ?? 0) + CGFloat(position) / 2 * fontScale
        }
        if style.allCaps == true { attributes[.librettoAllCaps] = true }
        if style.isHidden == true {
            if context.showsHiddenText {
                attributes[.underlineStyle] = NSUnderlineStyle([.single, .patternDot]).rawValue
            } else {
                attributes[.librettoHidden] = true
            }
        }
        if let spacing = style.characterSpacing, spacing != 0 {
            attributes[.kern] = CGFloat(spacing) / 20 * fontScale
        }
        let ink = attributes[.foregroundColor] as? PlatformColor ?? context.defaultTextColor
        if let alpha = style.fillAlpha { attributes[.foregroundColor] = ink.withAlphaComponent(alpha) }
        if let gradient = style.textGradient { attributes[.librettoGradient] = gradient }
        if let stroke = style.textStroke {
            if let gradient = stroke.gradient { attributes[.librettoStrokeGradient] = gradient }
            attributes[.strokeWidth] = -100 * stroke.width * fontScale / max(1, font.pointSize)
            attributes[.strokeColor] = ObjectRenderer.color(stroke.colorHex).withAlphaComponent(stroke.alpha)
        } else if style.outline == true {
            // Hollow letters: a positive stroke width draws the outline alone.
            attributes[.strokeWidth] = 3.0
            attributes[.strokeColor] = ink
        }
        if let mirror = style.reflection, mirror.startAlpha > 0 || mirror.endAlpha > 0 {
            attributes[.librettoReflection] = mirror
        }
        if let effect = style.textShadow {
            let shadow = NSShadow()
            shadow.shadowOffset = CGSize(width: effect.offset.x * fontScale, height: effect.offset.y * fontScale)
            shadow.shadowBlurRadius = effect.blur * fontScale / 2
            shadow.shadowColor = ObjectRenderer.color(effect.colorHex).withAlphaComponent(effect.alpha)
            attributes[.shadow] = shadow
        } else if style.shadow == true {
            let shadow = NSShadow()
            shadow.shadowOffset = CGSize(width: 1, height: 1)
            shadow.shadowBlurRadius = 1
            shadow.shadowColor = ink.withAlphaComponent(0.45)
            attributes[.shadow] = shadow
        } else if style.emboss == true || style.imprint == true {
            // Raised or pressed in: a light edge on one side of the letters.
            let edge = NSShadow()
            let offset: CGFloat = style.emboss == true ? -0.75 : 0.75
            edge.shadowOffset = CGSize(width: offset, height: offset)
            edge.shadowColor = context.scheme == .dark ? PlatformColor.black : PlatformColor.white
            attributes[.shadow] = edge
            attributes[.foregroundColor] = ink.withAlphaComponent(0.6)
        }
        if let glow = style.textGlow, glow.radius > 0 {
            let halo = NSShadow()
            halo.shadowOffset = .zero
            halo.shadowBlurRadius = glow.radius * fontScale
            halo.shadowColor = ObjectRenderer.color(glow.colorHex).withAlphaComponent(glow.alpha)
            if attributes[.shadow] == nil { attributes[.shadow] = halo }
            else { attributes[.librettoGlow] = halo }
        }
        if let revision {
            // In the colour of whoever made the change: added text underlined, removed text struck through.
            let color = reviewerColor(revision.author, scheme: context.scheme)
            attributes[.foregroundColor] = color
            if revision.kind.adds {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.underlineColor] = color
            } else {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = color
            }
        }
        return attributes
    }

    /// A colour of its own for each reviewer, as Word gives them.
    public static func reviewerColor(_ author: String?, scheme: ColorScheme) -> PlatformColor {
        let palette: [PlatformColor] = [.systemRed, .systemBlue, .systemGreen, .systemPurple, .systemOrange, .systemTeal]
        let hash = (author ?? "").unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        let color = palette[abs(hash) % palette.count]
        return color.resolved(for: scheme)
    }

    /// How a `w:u` kind is drawn; wavy lines, which TextKit lacks, as a single line.
    public static func underline(_ kind: String?) -> NSUnderlineStyle {
        switch kind {
        case "double", "wavyDouble": return .double
        case "thick", "wavyHeavy": return .thick
        case "dotted": return [.single, .patternDot]
        case "dottedHeavy": return [.thick, .patternDot]
        case "dash", "dashLong": return [.single, .patternDash]
        case "dashedHeavy", "dashLongHeavy": return [.thick, .patternDash]
        case "dotDash": return [.single, .patternDashDot]
        case "dashDotHeavy": return [.thick, .patternDashDot]
        case "dotDotDash": return [.single, .patternDashDotDot]
        case "dashDotDotHeavy": return [.thick, .patternDashDotDot]
        case "words": return [.single, .byWord]
        default: return .single
        }
    }

    /// Word's `w:highlight` names.
    public static let highlightColors = RunStyle.highlightColors

    private static let installedFamilies: Set<String> = {
        var names = Set(PlatformFont.installedFamilyNames)
        if !names.contains("Carlito") {
            for face in ["Regular", "Bold", "Italic", "BoldItalic"] {
                guard let file = Bundle.engine.url(forResource: "Carlito-" + face, withExtension: "ttf") else { continue }
                if CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil), face == "Regular" {
                    names.insert("Carlito")
                }
            }
        }
        return names
    }()

    /// Office fonts iOS lacks, by what iOS has that looks most like them.
    private static let substitutes: [String: String] = [
        "Times": "Times New Roman", "Arial CYR": "Arial",
        "Calibri": "Carlito", "Cambria": "Georgia", "Constantia": "Georgia", "Book Antiqua": "Palatino",
        "Garamond": "Baskerville", "Century": "Georgia", "Consolas": "Menlo", "Lucida Console": "Menlo",
        "MS Mincho": "Hiragino Mincho ProN", "ＭＳ 明朝": "Hiragino Mincho ProN", "Yu Mincho": "Hiragino Mincho ProN",
        "游明朝": "Hiragino Mincho ProN", "MS Gothic": "Hiragino Sans", "ＭＳ ゴシック": "Hiragino Sans",
        "Yu Gothic": "Hiragino Sans", "游ゴシック": "Hiragino Sans", "Meiryo": "Hiragino Sans", "メイリオ": "Hiragino Sans",
        "SimSun": "PingFang SC", "宋体": "PingFang SC", "Microsoft YaHei": "PingFang SC",
        "PMingLiU": "PingFang TC", "Microsoft JhengHei": "PingFang TC", "Malgun Gothic": "Apple SD Gothic Neo",
        "Batang": "Apple SD Gothic Neo", "맑은 고딕": "Apple SD Gothic Neo",
    ]

    public enum Script: Sendable { case latin, eastAsian, complex }

    /// The font a run's font name asks for, its theme's font for a theme font.
    public static func requestedFamily(_ name: String?, styles: StyleSheet, script: Script = .latin) -> String? {
        switch (name, script) {
        case (RunStyle.minorThemeFont?, .latin): return styles.minorFont
        case (RunStyle.majorThemeFont?, .latin): return styles.majorFont
        case (RunStyle.minorThemeFont?, .eastAsian): return styles.minorEastAsianFont
        case (RunStyle.majorThemeFont?, .eastAsian): return styles.majorEastAsianFont
        case (RunStyle.minorThemeFont?, .complex): return styles.minorComplexScriptFont
        case (RunStyle.majorThemeFont?, .complex): return styles.majorComplexScriptFont
        default: return name
        }
    }

    /// The installed family a font is drawn in: the font, or what stands in
    /// for it if it is not installed; `nil` for the system font.
    public static func installedFamily(for requested: String?, styles: StyleSheet? = nil) -> String? {
        guard let requested, !requested.isEmpty else { return nil }
        if installedFamilies.contains(requested) { return requested }
        let info = styles?.fonts[requested]
        if let alternate = info?.alternate, !alternate.isEmpty, installedFamilies.contains(alternate) { return alternate }
        if let family = substitutes[requested], installedFamilies.contains(family) { return family }
        if let alternate = info?.alternate, let family = substitutes[alternate], installedFamilies.contains(family) { return family }
        return info?.fallback.flatMap { installedFamilies.contains($0) ? $0 : nil }
    }

    /// The fonts a document's text is set in that are not installed, and
    /// what is drawn in their place, in alphabetical order.
    public static func fontSubstitutions(in document: WordDocument) -> [FontSubstitution] {
        var requested: Set<String> = []
        // A run's font is down to its paragraph's style, its own character style and its own font.
        var seen: Set<[String?]> = []
        for paragraph in document.allParagraphs {
            let styleID = paragraph.properties.styleID ?? document.styles.defaultParagraphStyleID
            for inline in paragraph.inlines where !inline.plainText.isEmpty {
                let direct = inline.format.style
                let isEastAsian = FontScripts.hasEastAsian(inline.plainText)
                guard seen.insert([
                    styleID, direct.characterStyleID, direct.fontName, direct.eastAsianFontName, isEastAsian ? "ea" : nil,
                ]).inserted else { continue }
                let style = document.styles.resolvedRunStyle(direct, paragraphStyleID: styleID)
                if let name = requestedFamily(style.fontName, styles: document.styles), !name.isEmpty {
                    requested.insert(name)
                }
                if isEastAsian, let name = requestedFamily(style.eastAsianFontName, styles: document.styles, script: .eastAsian),
                   !name.isEmpty {
                    requested.insert(name)
                }
            }
        }
        return requested.filter { !installedFamilies.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { FontSubstitution(requested: $0, replacement: installedFamily(for: $0, styles: document.styles)) }
    }

    public static func font(for style: RunStyle, styles: StyleSheet, scale: CGFloat = 1) -> PlatformFont {
        var size = CGFloat(style.fontSize ?? 22) / 2 * scale
        if style.verticalAlignment == .superscript || style.verticalAlignment == .subscript { size *= 0.65 }

        var descriptor: PlatformFontDescriptor
        if let family = installedFamily(for: requestedFamily(style.fontName, styles: styles), styles: styles) {
            descriptor = PlatformFontDescriptor(fontAttributes: [.family: family])
        } else {
            descriptor = PlatformFont.systemFont(ofSize: size).fontDescriptor
        }
        let bold = style.isBold == true
        let italic = style.isItalic == true
        if bold || italic {
            descriptor = descriptor.adding(bold: bold, italic: italic)
                ?? PlatformFont.systemFont(ofSize: size).fontDescriptor.adding(bold: bold, italic: italic) ?? descriptor
        }
        if !style.fontFeatures.isEmpty {
            var features = style.fontFeatures
            if style.smallCaps == true { features["smcp"] = true }
            let settings = features.sorted { $0.key < $1.key }.map { tag, enabled -> [String: Any] in
                [kCTFontOpenTypeFeatureTag as String: tag, kCTFontOpenTypeFeatureValue as String: enabled ? 1 : 0]
            }
            descriptor = descriptor.addingAttributes([.featureSettings: settings])
        } else if style.smallCaps == true {
            // The font's own small capitals: lower case type, small caps selector.
            descriptor = descriptor.addingSmallCaps
        }
        #if canImport(UIKit)
        let font = PlatformFont(descriptor: descriptor, size: size)
        #else
        let font = PlatformFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size)
        #endif
        // Text the font has no letters for goes to the fonts named for its script before the system's.
        let others = [(style.eastAsianFontName, Script.eastAsian), (style.complexScriptFontName, .complex)]
            .compactMap { installedFamily(for: requestedFamily($0.0, styles: styles, script: $0.1), styles: styles) }
            .filter { $0 != font.familyName }
            .map { family -> PlatformFontDescriptor in
                let plain = PlatformFontDescriptor(fontAttributes: [.family: family])
                return bold ? plain.adding(bold: true, italic: false) ?? plain : plain
            }
        guard !others.isEmpty else { return font }
        // Added to the face already found: a descriptor of a family alone and a list matches another face.
        let cascading = font.fontDescriptor.addingAttributes([.cascadeList: others])
        #if canImport(UIKit)
        return PlatformFont(descriptor: cascading, size: size)
        #else
        return PlatformFont(descriptor: cascading, size: size) ?? font
        #endif
    }

    // MARK: - Paragraphs

    public struct Indents: Sendable {
        /// Points from the text's leading edge.
        public var left: CGFloat
        public var right: CGFloat
        /// Where the first line starts, relative to `left`.
        public var firstLine: CGFloat

        public init(left: CGFloat, right: CGFloat, firstLine: CGFloat) {
            self.left = left
            self.right = right
            self.firstLine = firstLine
        }
    }

    public static func resolvedParagraph(_ direct: ParagraphProperties, context: RenderContext) -> ParagraphProperties {
        context.styles.resolvedParagraphProperties(direct)
    }

    /// The list a paragraph is in, its own or its style's.
    public static func listReference(_ resolved: ParagraphProperties) -> ListReference? {
        ListCounter.listReference(resolved)
    }

    public static func indents(
        direct: ParagraphProperties, resolved: ParagraphProperties, context: RenderContext
    ) -> Indents {
        // A list level's indentation sits between the style's and the paragraph's own.
        let level = listReference(resolved).flatMap { context.numbering.level($0.level, of: $0.numberingID) }
        let left = direct.indentLeft ?? level?.indentLeft ?? resolved.indentLeft ?? 0
        let firstLine = direct.indentFirstLine ?? level.flatMap { $0.hanging.map { -$0 } ?? $0.firstLine }
            ?? resolved.indentFirstLine ?? 0
        return Indents(
            left: CGFloat(left) / 20, right: CGFloat(resolved.indentRight ?? 0) / 20,
            firstLine: CGFloat(firstLine) / 20
        )
    }

    public static func paragraphStyle(
        _ direct: ParagraphProperties, context: RenderContext, isListItem: Bool
    ) -> NSParagraphStyle {
        let resolved = resolvedParagraph(direct, context: context)
        let indents = self.indents(direct: direct, resolved: resolved, context: context)
        let style = NSMutableParagraphStyle()
        if context.styles.autoHyphenation && resolved.suppressAutoHyphens != true { style.hyphenationFactor = 1 }
        if resolved.kinsoku == true { style.lineBreakStrategy = .standard }
        if let rtl = resolved.rightToLeft { style.baseWritingDirection = rtl ? .rightToLeft : .leftToRight }
        switch resolved.alignment ?? .leading {
        case .leading: style.alignment = .natural
        case .center: style.alignment = .center
        case .trailing: style.alignment = resolved.rightToLeft == true ? .left : .right
        case .justified: style.alignment = .justified
        }
        style.headIndent = max(0, indents.left)
        // A list item's label hangs in the indent; its text starts at the indent.
        style.firstLineHeadIndent = max(0, isListItem ? indents.left : indents.left + indents.firstLine)
        style.tailIndent = -max(0, indents.right)
        style.paragraphSpacingBefore = CGFloat(resolved.spacingBefore ?? 0) / 20
        style.paragraphSpacing = CGFloat(resolved.spacingAfter ?? 0) / 20
        // On a document grid a line is as many of the grid's lines tall as its type needs.
        var gridLine: CGFloat?
        if let pitch = context.linePitch, pitch > 0, resolved.snapsToGrid != false, resolved.lineSpacing?.rule != .exact {
            let font = self.font(
                for: context.styles.resolvedRunStyle(
                    RunStyle(), paragraphStyleID: direct.styleID ?? context.styles.defaultParagraphStyleID
                ),
                styles: context.styles
            )
            let natural = font.ascender - font.descender + font.leading
            gridLine = max(1, ((natural - 0.5) / pitch).rounded(.up)) * pitch
        }
        if let gridLine {
            switch resolved.lineSpacing {
            case let spacing? where spacing.rule == .atLeast:
                style.minimumLineHeight = max(gridLine, CGFloat(spacing.line) / 20)
            case let spacing?:
                style.minimumLineHeight = gridLine * max(1, CGFloat(spacing.line) / 240)
            case nil:
                style.minimumLineHeight = gridLine
            }
        } else if let spacing = resolved.lineSpacing {
            switch spacing.rule {
            case .auto:
                // Word's single spacing is a little looser than TextKit's.
                style.lineHeightMultiple = CGFloat(spacing.line) / 240 * 1.0
            case .exact:
                style.minimumLineHeight = CGFloat(spacing.line) / 20
                style.maximumLineHeight = CGFloat(spacing.line) / 20
            case .atLeast:
                style.minimumLineHeight = CGFloat(spacing.line) / 20
            }
        }
        style.defaultTabInterval = context.defaultTabInterval
        style.tabStops = (resolved.tabStops ?? []).compactMap { stop in
            let location = CGFloat(stop.position) / 20
            switch stop.alignment {
            case .left: return NSTextTab(textAlignment: .natural, location: location)
            case .center: return NSTextTab(textAlignment: .center, location: location)
            case .right: return NSTextTab(textAlignment: .right, location: location)
            case .decimal:
                return NSTextTab(textAlignment: .right, location: location, options: [
                    .columnTerminators: NSTextTab.columnTerminators(for: Locale.current),
                ])
            case .bar, .clear: return nil
            }
        }
        style.lineBreakMode = .byWordWrapping
        return style
    }

    /// Whether a paragraph is in a list, by its own properties or its style's.
    public static func isListItem(_ direct: ParagraphProperties, context: RenderContext) -> Bool {
        listReference(resolvedParagraph(direct, context: context)) != nil
    }
}

// MARK: - List labels

/// Numbers list paragraphs in reading order, the way Word counts them, and
/// places each label in the paragraph's indent.
public struct ListLabeler: Sendable {
    public let context: RenderContext
    private var counter: ListCounter
    private let picturePackage: DocumentPackage?

    public init(context: RenderContext) {
        self.context = context
        counter = ListCounter(styles: context.styles, numbering: context.numbering)
        picturePackage = context.numbering.picturePart.map { context.package.seen(fromPartAt: $0) }
    }

    /// The label for the next paragraph, or `nil` if it is not in a list.
    public mutating func label(for direct: ParagraphProperties) -> ListLabelBox? {
        guard let text = counter.label(for: direct) else { return nil }
        let resolved = Typography.resolvedParagraph(direct, context: context)
        let indents = Typography.indents(direct: direct, resolved: resolved, context: context)
        let position = max(0, indents.left + indents.firstLine)
        guard let level = Typography.listReference(resolved).flatMap({ context.numbering.level($0.level, of: $0.numberingID) })
        else { return ListLabelBox(text: text, indent: position) }

        var style = level.markerStyle
        // A bullet from a symbol font is drawn as the character it looks like, which that font lacks.
        if let name = style?.fontName, Self.symbolFonts.contains(where: { name.lowercased().hasPrefix($0) }) {
            style?.fontName = nil
        }
        if style == RunStyle() { style = nil }
        let font = Typography.font(
            for: context.styles.resolvedRunStyle(
                style ?? RunStyle(), paragraphStyleID: direct.styleID ?? context.styles.defaultParagraphStyleID
            ),
            styles: context.styles
        )
        var picture: CGImage?
        var size = CGSize.zero
        if let id = level.pictureID, let image = context.numbering.pictures[id], let picturePackage {
            picture = context.images.image(for: image, in: picturePackage, scheme: context.scheme)?.cgImage
            size = CGSize(width: image.width, height: image.height)
        }
        let width = picture == nil ? (text as NSString).size(withAttributes: [.font: font]).width : size.width
        let start: CGFloat
        switch level.alignment {
        case .left: start = position
        case .center: start = position - width / 2
        case .right: start = position - width
        }
        let end = start + width
        var textStart: CGFloat?
        switch level.suffix {
        case .tab:
            // The text starts at the indent, or past a marker that reaches it, at the next tab stop.
            if end > indents.left - 0.5 {
                let stops = (resolved.tabStops ?? []).map { CGFloat($0.position) / 20 }.filter { $0 > end + 0.5 }
                let interval = max(context.defaultTabInterval, 1)
                textStart = min(stops.min() ?? .greatestFiniteMagnitude, (floor((end + 0.5) / interval) + 1) * interval)
            }
        case .space:
            textStart = end + (" " as NSString).size(withAttributes: [.font: font]).width
        case .nothing:
            textStart = end
        }
        return ListLabelBox(text: text, indent: position, alignment: level.alignment, textStart: textStart,
                            style: style, picture: picture, pictureSize: size)
    }

    private static let symbolFonts = ["symbol", "wingdings", "webdings"]

    public static func bullet(_ text: String) -> String { ListCounter.bullet(text) }

    public static func format(_ value: Int, as format: String) -> String { ListCounter.format(value, as: format) }
}
#endif
