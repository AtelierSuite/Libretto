#if canImport(UIKit) || canImport(AppKit)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Draws shapes, text boxes, charts and SmartArt diagrams as pictures, for
/// the pages, the reader and the PDF to show.
public enum ObjectRenderer: Sendable {
    /// An object drawn at a size; in the dark scheme, text of no colour of its own set straight on the page is light, as the body's is.
    /// The picture reaches past the object's frame as far as its `overhang`: what is turned, and its effects.
    public static func image(for object: DrawingObject, size: CGSize, scheme: ColorScheme = .light) -> PlatformImage {
        let frame = CGSize(width: max(1, size.width), height: max(1, size.height))
        let past = overhang(for: object, size: frame)
        let canvas = CGSize(width: frame.width + past.left + past.right, height: frame.height + past.top + past.bottom)
        return PlatformImage.drawn(size: canvas) { context in
            context.translateBy(x: past.left, y: past.top)
            let bounds = CGRect(origin: .zero, size: frame)
            switch object {
            case .shape(let shape):
                draw(shape, in: bounds, context: context, scheme: scheme)
            case .diagram(let shapes):
                drawDiagram(shapes, in: bounds, context: context)
            case .group(let group):
                drawGroup(group, in: bounds, context: context, scheme: scheme)
            case .chart(let chart):
                ChartDrawing(chart: chart, context: context, bounds: bounds).draw()
            }
        }
    }

    public static func color(_ hex: String?, fallback: PlatformColor = .clear) -> PlatformColor {
        guard let hex, hex.count == 6, let value = Int(hex, radix: 16) else { return fallback }
        return PlatformColor.sRGB(
            red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1
        )
    }

    // MARK: - Past the frame

    /// How far an object is drawn past each edge of its frame, in points.
    public struct Overhang: Equatable, Sendable {
        public var top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0

        public static let zero = Overhang()

        public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        /// The same, for the object drawn `scale` times as large.
        public func scaled(by scale: CGFloat) -> Overhang {
            Overhang(top: top * scale, left: left * scale, bottom: bottom * scale, right: right * scale)
        }

        /// A frame grown by this much on each side.
        public func around(_ frame: CGRect) -> CGRect {
            CGRect(x: frame.minX - left, y: frame.minY - top, width: frame.width + left + right, height: frame.height + top + bottom)
        }
    }

    static func pictureOverhang(_ picture: InlineImage) -> Overhang {
        guard let style = picture.pictureStyle, let shadow = style.shadow else { return .zero }
        let delta = shadowOffset(shadow, of: style)
        return Overhang(top: max(0, shadow.blur - delta.height), left: max(0, shadow.blur - delta.width),
                        bottom: max(0, shadow.blur + delta.height), right: max(0, shadow.blur + delta.width))
    }

    /// How far an object at a size is drawn past its frame: the corners of a turned shape, and
    /// with `effects`, its shadow and glow and the heads on its line's ends. Text keeps clear
    /// of a turned shape's corners, as in Word, but not of its effects.
    public static func overhang(for object: DrawingObject, size: CGSize, effects: Bool = true) -> Overhang {
        let bounds = CGRect(origin: .zero, size: size)
        let drawn: CGRect
        switch object {
        case .shape(let shape):
            drawn = drawnBounds(of: shape, in: bounds, effects: effects)
        case .group(let group):
            let scaleX = size.width / max(group.width, 0.01)
            let scaleY = size.height / max(group.height, 0.01)
            drawn = group.shapes.reduce(bounds) { union, shape in
                guard let frame = shape.frame else { return union }
                let rect = CGRect(x: frame.x * scaleX, y: frame.y * scaleY, width: frame.width * scaleX, height: frame.height * scaleY)
                return union.union(drawnBounds(of: shape, in: rect, effects: effects))
            }
        case .chart, .diagram:
            return .zero
        }
        func past(_ value: CGFloat) -> CGFloat { value > 0.01 ? ceil(value * 4) / 4 : 0 }
        return Overhang(
            top: past(bounds.minY - drawn.minY), left: past(bounds.minX - drawn.minX),
            bottom: past(drawn.maxY - bounds.maxY), right: past(drawn.maxX - bounds.maxX)
        )
    }

    /// Where a shape in a frame is drawn, turned and with its effects.
    static func drawnBounds(of shape: ShapeSpec, in rect: CGRect, effects: Bool) -> CGRect {
        let turned = rect.applying(turn(shape, in: rect))
        guard effects else { return turned }
        var drawn = turned
        if let shadow = shape.shadow {
            let offset = shadowOffset(shadow, of: shape)
            drawn = drawn.union(turned.offsetBy(dx: offset.width, dy: offset.height).insetBy(dx: -shadow.blur, dy: -shadow.blur))
        }
        if let glow = shape.glow {
            drawn = drawn.union(turned.insetBy(dx: -glow.radius, dy: -glow.radius))
        }
        // A line's heads reach out either side of it, and past its ends if they sit on them.
        let heads = [shape.lineStart, shape.lineEnd].compactMap { $0 }
        if shape.lineHex != nil, isLine(shape), !heads.isEmpty {
            let reach = heads.map { max($0.width, $0.length) }.max()! * max(0.5, shape.lineWidth) / 2 + shape.lineWidth
            drawn = drawn.union(turned.insetBy(dx: -reach, dy: -reach))
        }
        return drawn
    }

    /// How far a shadow is set off on the page: the way the shape is turned too, if it turns with it.
    static func shadowOffset(_ shadow: ShapeShadow, of shape: ShapeSpec) -> CGSize {
        let offset = CGPoint(x: shadow.offset.x, y: shadow.offset.y)
        guard shadow.turnsWithShape else { return CGSize(width: offset.x, height: offset.y) }
        let turned = offset.applying(CGAffineTransform(rotationAngle: shape.rotation * .pi / 180))
        return CGSize(width: turned.x, height: turned.y)
    }

    /// Casts a shadow from what is drawn next, set off and blurred as much on the page as it says.
    /// Core Graphics measures a shadow in the context's base space, so it is set there, from the
    /// page's space: the context's, less the shape's own turn.
    private static func castShadow(_ shadow: ShapeShadow, of shape: ShapeSpec, in rect: CGRect, context: CGContext) {
        let offset = shadowOffset(shadow, of: shape)
        let ctm = turn(shape, in: rect).inverted().concatenating(context.ctm)
        let (base, scale) = baseSpace(offset, ctm: ctm)
        let ink = color(shadow.colorHex).withAlphaComponent(CGFloat(shadow.alpha)).cgColor
        context.setShadow(offset: base, blur: CGFloat(shadow.blur) * scale, color: ink)
    }

    /// An offset in the space a transform draws from, in the context's base space, where shadows are
    /// measured, and how many base units a point is there. A UIKit context's base space is its own
    /// points, down the page; any other's, its pixels, up it.
    static func baseSpace(_ offset: CGSize, ctm: CGAffineTransform) -> (offset: CGSize, scale: CGFloat) {
        var scale = sqrt(abs(ctm.a * ctm.d - ctm.b * ctm.c))
        var base = CGSize(width: offset.width * ctm.a + offset.height * ctm.c, height: offset.width * ctm.b + offset.height * ctm.d)
        #if canImport(UIKit)
        let pixels = max(scale, 0.0001)
        base = CGSize(width: base.width / pixels, height: -base.height / pixels)
        scale = 1
        #endif
        return (base, scale)
    }

    /// How a shape is turned about its middle.
    static func turn(_ shape: ShapeSpec, in rect: CGRect) -> CGAffineTransform {
        guard shape.rotation.truncatingRemainder(dividingBy: 360) != 0 else { return .identity }
        return CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .rotated(by: shape.rotation * .pi / 180)
            .translatedBy(x: -rect.midX, y: -rect.midY)
    }

    // MARK: - Shapes

    /// Where a shape's outline runs within its picture: in from each edge by half its line, so
    /// the stroke stays inside, but never past the middle, so a line as thin as a rule keeps a
    /// place to run along rather than having nowhere at all.
    public static func outlineRect(for shape: ShapeSpec, in rect: CGRect) -> CGRect {
        let margin = shape.lineWidth / 2 + 0.5
        return rect.insetBy(dx: min(margin, rect.width / 2), dy: min(margin, rect.height / 2))
    }

    /// A shape in a frame, turned about its middle with its text, as its own transform says.
    public static func draw(_ shape: ShapeSpec, in rect: CGRect, context: CGContext, scheme: ColorScheme = .light, textScale: CGFloat = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(turn(shape, in: rect))
        if case .picture(_, let bytes) = shape.media, let image = PlatformImage(data: bytes) {
            context.concatenate(mirror(shape, in: rect))
            #if canImport(UIKit)
            image.draw(in: rect)
            #else
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            #endif
            return
        }
        if case .chart(let chart) = shape.media {
            context.concatenate(mirror(shape, in: rect))
            context.translateBy(x: rect.minX, y: rect.minY)
            ChartDrawing(chart: chart, context: context, bounds: CGRect(origin: .zero, size: rect.size)).draw()
            return
        }
        drawUnturned(shape, in: rect, context: context, scheme: scheme, textScale: textScale)
    }

    private static func drawUnturned(_ shape: ShapeSpec, in rect: CGRect, context: CGContext, scheme: ColorScheme, textScale: CGFloat = 1) {
        context.saveGState()
        if let glow = shape.glow {
            context.saveGState()
            context.concatenate(mirror(shape, in: rect))
            draw(glow, around: outlinePath(shape, in: rect), context: context)
            context.restoreGState()
        }
        // The fill and line cast one shadow together; the text, none of its own.
        if let shadow = shape.shadow {
            castShadow(shadow, of: shape, in: rect, context: context)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        context.concatenate(mirror(shape, in: rect))
        drawOutline(shape, in: rect, context: context)
        if shape.shadow != nil { context.endTransparencyLayer() }
        context.restoreGState()
        guard !shape.text.isEmpty else { return }
        // Text is never mirrored; flipped top to bottom, it is upside down.
        context.saveGState()
        defer { context.restoreGState() }
        if shape.flipsVertically {
            context.concatenate(CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: .pi)
                .translatedBy(x: -rect.midX, y: -rect.midY))
        }
        drawText(shape, in: rect, context: context, scheme: scheme, scale: textScale)
    }

    /// How a shape's outline and fill are mirrored about its middle.
    static func mirror(_ shape: ShapeSpec, in rect: CGRect) -> CGAffineTransform {
        guard shape.flipsHorizontally || shape.flipsVertically else { return .identity }
        return CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: shape.flipsHorizontally ? -1 : 1, y: shape.flipsVertically ? -1 : 1)
            .translatedBy(x: -rect.midX, y: -rect.midY)
    }

    /// The path a shape's outline runs along.
    static func outlinePath(_ shape: ShapeSpec, in rect: CGRect) -> PlatformBezierPath {
        let inset = outlineRect(for: shape, in: rect)
        return shape.outline.map { self.path($0, in: inset) } ?? self.path(shape.geometry, in: inset)
    }

    /// A glow around a path: its silhouette in the glow's colour, a little wider, blurred out as far as
    /// the glow reaches, and cleared again inside the outline, so only the glow around it is seen.
    private static func draw(_ glow: ShapeGlow, around path: PlatformBezierPath, context: CGContext) {
        let scale = baseSpace(.zero, ctm: context.ctm).scale
        let ink = color(glow.colorHex).withAlphaComponent(CGFloat(glow.alpha))
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setShadow(offset: .zero, blur: CGFloat(glow.radius) * scale, color: ink.cgColor)
        ink.setFill()
        ink.setStroke()
        path.lineWidth = CGFloat(glow.radius) * 0.6
        path.fill()
        path.stroke()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setBlendMode(.clear)
        path.fill()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// The preset outlines drawn as a line from corner to corner, with heads at their ends if they have any.
    static func isLine(_ shape: ShapeSpec) -> Bool {
        shape.connectorDirections != nil || (shape.outline == nil && ["line", "straightConnector1"].contains(shape.geometry))
    }

    /// How far a line stops short of its end so it doesn't show past the head there.
    private static func shortfall(of head: ShapeLineEnd?, lineWidth: CGFloat) -> CGFloat {
        switch head?.kind {
        case .triangle?, .stealth?: return CGFloat(head!.length) * lineWidth / 2
        default: return 0
        }
    }

    /// A line's head at its end `tip`, the line running in `direction` into it.
    private static func draw(_ head: ShapeLineEnd, at tip: CGPoint, direction: CGPoint, lineWidth: CGFloat) {
        let length = CGFloat(head.length) * lineWidth, width = CGFloat(head.width) * lineWidth
        let along = direction, across = CGPoint(x: -direction.y, y: direction.x)
        func point(_ back: CGFloat, _ side: CGFloat) -> CGPoint {
            CGPoint(x: tip.x - along.x * back + across.x * side, y: tip.y - along.y * back + across.y * side)
        }
        let path = PlatformBezierPath()
        switch head.kind {
        case .triangle:
            path.move(to: tip)
            path.addLine(to: point(length, width / 2))
            path.addLine(to: point(length, -width / 2))
            path.close()
            path.fill()
        case .stealth:
            path.move(to: tip)
            path.addLine(to: point(length, width / 2))
            path.addLine(to: point(length * 0.6, 0))
            path.addLine(to: point(length, -width / 2))
            path.close()
            path.fill()
        case .diamond:
            path.move(to: point(-length / 2, 0))
            path.addLine(to: point(0, width / 2))
            path.addLine(to: point(length / 2, 0))
            path.addLine(to: point(0, -width / 2))
            path.close()
            path.fill()
        case .oval:
            // An ellipse about the end, as long as the head along the line and as wide across it.
            let steps = 24
            for step in 0...steps {
                let angle = CGFloat(step) / CGFloat(steps) * 2 * .pi
                let at = point(-cos(angle) * length / 2, sin(angle) * width / 2)
                if step == 0 { path.move(to: at) } else { path.addLine(to: at) }
            }
            path.close()
            path.fill()
        case .arrow:
            path.move(to: point(length, width / 2))
            path.addLine(to: tip)
            path.addLine(to: point(length, -width / 2))
            path.lineWidth = lineWidth
            path.stroke()
        }
    }

    /// A shape's fill and its line.
    private static func drawOutline(_ shape: ShapeSpec, in rect: CGRect, context: CGContext) {
        var path = outlinePath(shape, in: rect)
        // A line with heads runs from corner to corner, stopping short where a head covers its end.
        let heads = shape.lineHex != nil && isLine(shape) && (shape.lineStart != nil || shape.lineEnd != nil)
        let inset = outlineRect(for: shape, in: rect)
        let start = CGPoint(x: inset.minX, y: inset.minY), end = CGPoint(x: inset.maxX, y: inset.maxY)
        let span = hypot(end.x - start.x, end.y - start.y)
        let direction = span > 0 ? CGPoint(x: (end.x - start.x) / span, y: (end.y - start.y) / span) : CGPoint(x: 1, y: 0)
        var firstDirection = direction
        var lastDirection = direction
        if let route = shape.connectorDirections, route.count == 2 {
            firstDirection = CGPoint(x: route[0].x, y: route[0].y)
            lastDirection = CGPoint(x: route[1].x, y: route[1].y)
        } else if heads {
            let width = max(0.5, CGFloat(shape.lineWidth))
            let back = min(span / 2, shortfall(of: shape.lineStart, lineWidth: width))
            let forward = min(span / 2, shortfall(of: shape.lineEnd, lineWidth: width))
            path = PlatformBezierPath()
            path.move(to: CGPoint(x: start.x + direction.x * back, y: start.y + direction.y * back))
            path.addLine(to: CGPoint(x: end.x - direction.x * forward, y: end.y - direction.y * forward))
        }
        if let gradient = shape.gradient {
            context.saveGState()
            path.addClip()
            fill(gradient, of: shape, in: rect, context: context)
            context.restoreGState()
        } else if let pattern = shape.pattern {
            context.saveGState()
            path.addClip()
            fill(pattern, in: rect, context: context)
            context.restoreGState()
        } else if let fill = shape.fillHex {
            color(fill).withAlphaComponent(CGFloat(shape.fillAlpha)).setFill()
            path.fill()
        }
        if let line = shape.lineHex {
            color(line).withAlphaComponent(CGFloat(shape.lineAlpha)).setStroke()
            path.lineWidth = max(0.5, shape.lineWidth)
            if shape.hasRoundCaps { path.lineCapStyle = .round }
            if let dashes = shape.lineDashes, !dashes.isEmpty {
                let lengths = dashes.map { CGFloat($0) * path.lineWidth }
                path.setLineDash(lengths, count: lengths.count, phase: 0)
            }
            path.stroke()
            if heads {
                // Solid, in the line's colour, whatever its dashes.
                let ink = color(line).withAlphaComponent(CGFloat(shape.lineAlpha))
                ink.setFill()
                ink.setStroke()
                let width = path.lineWidth
                if let head = shape.lineStart {
                    draw(head, at: start, direction: CGPoint(x: -firstDirection.x, y: -firstDirection.y), lineWidth: width)
                }
                if let head = shape.lineEnd { draw(head, at: end, direction: lastDirection, lineWidth: width) }
            }
        }
    }

    /// A gradient across a shape's frame, in whatever it is clipped to.
    static func fill(_ gradient: ShapeGradient, of shape: ShapeSpec, in rect: CGRect, context: CGContext) {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colors = gradient.stops.map { stop -> CGColor in
            let value = Int(stop.colorHex, radix: 16) ?? 0
            return CGColor(
                srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255, alpha: CGFloat(stop.alpha)
            )
        }
        var locations = gradient.stops.map { CGFloat($0.position) }
        guard let drawn = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: &locations) else { return }
        // One that doesn't turn with its shape is drawn unturned.
        if !gradient.turnsWithShape { context.concatenate(turn(shape, in: rect).inverted()) }
        let ends: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch gradient.kind {
        case .linear(let angle, let scaled):
            var box = rect
            if scaled {
                // At its angle in a square, the square then stretched to the frame.
                context.translateBy(x: rect.minX, y: rect.minY)
                context.scaleBy(x: max(rect.width, 0.01), y: max(rect.height, 0.01))
                box = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            let radians = angle * .pi / 180
            let direction = CGPoint(x: cos(radians), y: sin(radians))
            // From corner to corner along it, so the first and last colours just reach the frame's corners.
            let half = (abs(direction.x) * box.width + abs(direction.y) * box.height) / 2
            let start = CGPoint(x: box.midX - direction.x * half, y: box.midY - direction.y * half)
            let end = CGPoint(x: box.midX + direction.x * half, y: box.midY + direction.y * half)
            context.drawLinearGradient(drawn, start: start, end: end, options: ends)
        case .path(let focus, _):
            // Out from the middle of the focus to the farthest corner, stretched with the frame.
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: max(rect.width, 0.01), y: max(rect.height, 0.01))
            let center = CGPoint(x: (focus.left + 1 - focus.right) / 2, y: (focus.top + 1 - focus.bottom) / 2)
            let radius = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)]
                .map { hypot($0.x - center.x, $0.y - center.y) }.max() ?? 1
            context.drawRadialGradient(
                drawn, startCenter: center, startRadius: 0, endCenter: center, endRadius: max(radius, 0.01), options: ends
            )
        }
    }

    /// How large a pattern's pixel is, in points: as on a screen at 96 to the inch.
    static let patternPixel: CGFloat = 0.75

    /// A pattern's tile, over and over from the frame's top left corner, in whatever it is clipped to.
    /// A preset not drawn as Word draws it is filled with its two colours mixed half and half.
    private static func fill(_ pattern: ShapePattern, in rect: CGRect, context: CGContext) {
        color(pattern.backgroundHex).setFill()
        PlatformGraphics.fill(rect)
        let unit = patternPixel
        let columns = Int(ceil(rect.width / unit)), rows = Int(ceil(rect.height / unit))
        let path = CGMutablePath()
        for row in 0..<rows {
            var run: Int?
            for column in 0...columns {
                let on = column < columns
                    && (ShapePattern.isForeground(pattern.preset, x: column % 8, y: row % 8) ?? ShapePattern.isForeground(
                        "pct50", x: column % 8, y: row % 8) ?? false)
                if on, run == nil { run = column }
                if !on, let start = run {
                    path.addRect(CGRect(x: rect.minX + CGFloat(start) * unit, y: rect.minY + CGFloat(row) * unit,
                                        width: CGFloat(column - start) * unit, height: unit))
                    run = nil
                }
            }
        }
        context.addPath(path)
        context.setFillColor(color(pattern.foregroundHex).cgColor)
        context.fillPath()
    }

    /// A shape's text, in its own area, or its part of the text its linked boxes share.
    private static func drawText(_ shape: ShapeSpec, in rect: CGRect, context: CGContext, scheme: ColorScheme, scale: CGFloat) {
        let ink: PlatformColor = shape.fillHex == nil && scheme == .dark ? .white : .black
        let fallbackColor = color(shape.textColorHex, fallback: shape.isTextBox || shape.fillHex == nil ? ink : .white)
        let text: NSAttributedString
        if let paragraphs = shape.formattedParagraphs {
            text = formattedText(paragraphs, color: fallbackColor, centred: !shape.isTextBox, scale: scale)
        } else {
            let style = NSMutableParagraphStyle()
            style.alignment = shape.isTextBox ? .natural : .center
            text = NSAttributedString(string: shape.text, attributes: [
                .font: PlatformFont.systemFont(ofSize: (shape.fontSize ?? 11) * scale), .foregroundColor: fallbackColor,
                .paragraphStyle: style,
            ])
        }
        var area = textArea(for: shape, in: rect)
        // Text running down or up is set across the area's height, and turned a quarter about its middle.
        if shape.textDirection != .horizontal {
            context.translateBy(x: area.midX, y: area.midY)
            context.rotate(by: shape.textDirection == .down ? .pi / 2 : -.pi / 2)
            area = CGRect(x: -area.height / 2, y: -area.width / 2, width: area.height, height: area.width)
        }
        if shape.linkedText != nil || shape.textColumns > 1 {
            drawLinked(text, shape, in: area)
            return
        }
        let height = ceil(text.boundingRect(with: CGSize(width: area.width, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
        // Where the document says; else a text box's text runs from the top, and a shape's sits in its middle.
        let top: CGFloat
        switch shape.textAnchor ?? (shape.isTextBox ? .top : .middle) {
        case .top: top = area.minY
        case .middle: top = area.midY - min(height, area.height) / 2
        case .bottom: top = area.maxY - min(height, area.height)
        }
        text.draw(with: CGRect(x: area.minX, y: top, width: area.width, height: min(height, area.height)),
                  options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine], context: nil)
    }

    /// A linked text box's part of the text that runs through its boxes: what is left after the
    /// boxes before it are full, as much as fits in its own area, from the top.
    private static func drawLinked(_ text: NSAttributedString, _ shape: ShapeSpec, in area: CGRect) {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let previous = shape.linkedText.map { Array($0.areas.prefix($0.index)) } ?? []
        let columns = shape.columnFrames(width: area.width, height: area.height)
        for frame in previous + columns {
            let container = NSTextContainer(size: CGSize(width: frame.width, height: frame.height))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
        }
        for (index, column) in columns.enumerated() {
            let glyphs = layout.glyphRange(for: layout.textContainers[previous.count + index])
            if glyphs.length > 0 {
                layout.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: area.minX + column.x, y: area.minY))
            }
        }
    }

    /// Where a shape's text goes: in from its edges by the document's insets, else by Libretto's own from its outline.
    public static func textArea(for shape: ShapeSpec, in rect: CGRect) -> CGRect {
        guard let insets = shape.textInsets else { return outlineRect(for: shape, in: rect).insetBy(dx: 7, dy: 4) }
        return CGRect(
            x: rect.minX + insets.left, y: rect.minY + insets.top,
            width: max(1, rect.width - insets.left - insets.right), height: max(1, rect.height - insets.top - insets.bottom)
        )
    }

    /// A shape's text in the formatting each of its paragraphs and runs has.
    public static func formattedText(_ paragraphs: [ShapeParagraph], color fallback: PlatformColor, centred: Bool, scale: CGFloat = 1) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for (index, paragraph) in paragraphs.enumerated() {
            let style = NSMutableParagraphStyle()
            switch paragraph.alignment {
            case .center?: style.alignment = .center
            case .trailing?: style.alignment = .right
            case .justified?: style.alignment = .justified
            case .leading?: style.alignment = .left
            default: style.alignment = centred ? .center : .natural
            }
            style.paragraphSpacingBefore = paragraph.spaceBefore * scale
            style.paragraphSpacing = paragraph.spaceAfter * scale
            if let multiple = paragraph.lineHeightMultiple { style.lineHeightMultiple = multiple }
            let runs = paragraph.runs.isEmpty ? [ShapeRun(text: "")] : paragraph.runs
            for (runIndex, run) in runs.enumerated() {
                var string = run.text
                if runIndex == runs.count - 1, index < paragraphs.count - 1 { string += "\n" }
                guard !string.isEmpty else { continue }
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: Typography.font(for: run.style, styles: StyleSheet(), scale: scale),
                    .foregroundColor: run.style.colorHex.map { color($0) } ?? fallback,
                    .paragraphStyle: style,
                ]
                if run.style.underline == true { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.style.isStruckThrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                text.append(NSAttributedString(string: run.style.allCaps == true ? string.uppercased() : string, attributes: attributes))
            }
        }
        return text
    }

    /// An outline of a shape's own, scaled from the size it was drawn at to fill a rectangle.
    public static func path(_ outline: ShapeOutline, in rect: CGRect) -> PlatformBezierPath {
        let scaleX = outline.width > 0 ? rect.width / outline.width : 1
        let scaleY = outline.height > 0 ? rect.height / outline.height : 1
        func point(_ point: ShapePoint) -> CGPoint {
            CGPoint(x: rect.minX + point.x * scaleX, y: rect.minY + point.y * scaleY)
        }
        let path = PlatformBezierPath()
        var isOpen = false
        for element in outline.elements {
            switch element {
            case .move(let to):
                path.move(to: point(to))
                isOpen = true
            case .line(let to) where isOpen:
                path.addLine(to: point(to))
            case .quadCurve(let to, let control) where isOpen:
                path.addQuadCurve(to: point(to), controlPoint: point(control))
            case .curve(let to, let control1, let control2) where isOpen:
                path.addCurve(to: point(to), controlPoint1: point(control1), controlPoint2: point(control2))
            case .close where isOpen:
                path.close()
            default:
                break
            }
        }
        return path
    }

    /// A preset geometry's outline, as near as these come to Word's.
    public static func path(_ geometry: String, in rect: CGRect) -> PlatformBezierPath {
        let (x, y, w, h) = (rect.minX, rect.minY, rect.width, rect.height)
        func polygon(_ points: [(CGFloat, CGFloat)]) -> PlatformBezierPath {
            let path = PlatformBezierPath()
            for (index, point) in points.enumerated() {
                let location = CGPoint(x: x + w * point.0, y: y + h * point.1)
                if index == 0 { path.move(to: location) } else { path.addLine(to: location) }
            }
            path.close()
            return path
        }
        switch geometry {
        case "roundRect", "flowChartAlternateProcess", "wedgeRoundRectCallout":
            return PlatformBezierPath(roundedRect: rect, cornerRadius: min(w, h) * 0.16)
        case "ellipse", "flowChartConnector", "donut", "cloud", "wedgeEllipseCallout":
            return PlatformBezierPath(ovalIn: rect)
        case "triangle", "flowChartExtract":
            return polygon([(0.5, 0), (1, 1), (0, 1)])
        case "rtTriangle":
            return polygon([(0, 0), (1, 1), (0, 1)])
        case "diamond", "flowChartDecision":
            return polygon([(0.5, 0), (1, 0.5), (0.5, 1), (0, 0.5)])
        case "parallelogram", "flowChartInputOutput":
            return polygon([(0.25, 0), (1, 0), (0.75, 1), (0, 1)])
        case "trapezoid":
            return polygon([(0.2, 0), (0.8, 0), (1, 1), (0, 1)])
        case "pentagon", "homePlate":
            return geometry == "homePlate" ? polygon([(0, 0), (0.8, 0), (1, 0.5), (0.8, 1), (0, 1)])
                : polygon([(0.5, 0), (1, 0.38), (0.81, 1), (0.19, 1), (0, 0.38)])
        case "hexagon":
            return polygon([(0.25, 0), (0.75, 0), (1, 0.5), (0.75, 1), (0.25, 1), (0, 0.5)])
        case "octagon":
            return polygon([(0.3, 0), (0.7, 0), (1, 0.3), (1, 0.7), (0.7, 1), (0.3, 1), (0, 0.7), (0, 0.3)])
        case "chevron":
            return polygon([(0, 0), (0.75, 0), (1, 0.5), (0.75, 1), (0, 1), (0.25, 0.5)])
        case "rightArrow":
            return polygon([(0, 0.25), (0.6, 0.25), (0.6, 0), (1, 0.5), (0.6, 1), (0.6, 0.75), (0, 0.75)])
        case "leftArrow":
            return polygon([(1, 0.25), (0.4, 0.25), (0.4, 0), (0, 0.5), (0.4, 1), (0.4, 0.75), (1, 0.75)])
        case "upArrow":
            return polygon([(0.25, 1), (0.25, 0.4), (0, 0.4), (0.5, 0), (1, 0.4), (0.75, 0.4), (0.75, 1)])
        case "downArrow":
            return polygon([(0.25, 0), (0.25, 0.6), (0, 0.6), (0.5, 1), (1, 0.6), (0.75, 0.6), (0.75, 0)])
        case "plus", "mathPlus":
            return polygon([(0.35, 0), (0.65, 0), (0.65, 0.35), (1, 0.35), (1, 0.65), (0.65, 0.65), (0.65, 1),
                            (0.35, 1), (0.35, 0.65), (0, 0.65), (0, 0.35), (0.35, 0.35)])
        case "star5":
            let points = (0..<10).map { index -> (CGFloat, CGFloat) in
                let angle = CGFloat(index) * .pi / 5 - .pi / 2
                let radius: CGFloat = index % 2 == 0 ? 0.5 : 0.2
                return (0.5 + cos(angle) * radius, 0.5 + sin(angle) * radius + 0.03)
            }
            return polygon(points)
        case "line", "straightConnector1", "bentConnector3", "curvedConnector3":
            let path = PlatformBezierPath()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        default:
            return PlatformBezierPath(rect: rect)
        }
    }

    // MARK: - Groups

    /// A group's shapes, each in its frame, the group stretched to fill the picture as Word stretches it.
    private static func drawGroup(_ group: ShapeGroup, in bounds: CGRect, context: CGContext, scheme: ColorScheme) {
        let scaleX = bounds.width / max(group.width, 0.01)
        let scaleY = bounds.height / max(group.height, 0.01)
        for shape in group.shapes {
            guard let frame = shape.frame else { continue }
            let rect = CGRect(
                x: bounds.minX + frame.x * scaleX, y: bounds.minY + frame.y * scaleY,
                width: frame.width * scaleX, height: frame.height * scaleY
            )
            draw(shape, in: rect, context: context, scheme: scheme)
        }
    }

    // MARK: - Diagrams

    private static func drawDiagram(_ shapes: [ShapeSpec], in bounds: CGRect, context: CGContext) {
        let frames = shapes.compactMap(\.frame)
        let width = frames.map { $0.x + $0.width }.max() ?? 1
        let height = frames.map { $0.y + $0.height }.max() ?? 1
        let reach = shapes.filter(isLine).map { shape in
            let heads = [shape.lineStart, shape.lineEnd].compactMap { $0 }
            return (heads.map { max($0.width, $0.length) }.max() ?? 0) * shape.lineWidth / 2
        }.max() ?? 0
        let padding = min(reach, min(bounds.width, bounds.height) / 4)
        let scale = min((bounds.width - padding * 2) / max(width, 1), (bounds.height - padding * 2) / max(height, 1))
        for shape in shapes {
            guard let frame = shape.frame else { continue }
            var rect = CGRect(x: padding + frame.x * scale, y: padding + frame.y * scale,
                              width: frame.width * scale, height: frame.height * scale)
            if isLine(shape) {
                let margin = shape.lineWidth / 2 + 0.5
                rect = rect.insetBy(dx: -margin, dy: -margin)
            }
            draw(shape, in: rect, context: context, textScale: scale)
        }
    }
}

/// A chart drawn from its cached values: title, plot, axes and legend.
private struct ChartDrawing {
    private let pictures = NSCache<NSString, PlatformImage>()
    let chart: ChartSpec
    let context: CGContext
    let bounds: CGRect

    private func paint(_ path: PlatformBezierPath, gradient: ShapeGradient?, in frame: CGRect? = nil, stroke: Bool = false) {
        guard let gradient else {
            if stroke { path.stroke() } else { path.fill() }
            return
        }
        context.saveGState()
        defer { context.restoreGState() }
        if stroke {
            context.addPath(path.cgPath)
            context.setLineWidth(path.lineWidth)
            context.replacePathWithStrokedPath()
            context.clip()
        } else {
            path.addClip()
        }
        ObjectRenderer.fill(gradient, of: ShapeSpec(), in: frame ?? path.bounds, context: context)
    }

    static let palette = ["4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "264478", "9E480E"]

    private let labelFont = PlatformFont.systemFont(ofSize: 8)

    /// How a series is drawn: its own kind in a combined chart, else the chart's.
    private func kind(of index: Int) -> ChartSpec.Kind {
        chart.series[index].kind ?? chart.kind
    }

    private func seriesColor(_ index: Int) -> PlatformColor {
        ObjectRenderer.color(chart.series[index].colorHex ?? Self.palette[index % Self.palette.count])
    }

    private func label(_ text: String, at point: CGPoint, alignment: NSTextAlignment = .center, width: CGFloat = 60) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        let attributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: PlatformColor.darkGray, .paragraphStyle: style]
        let x = alignment == .center ? point.x - width / 2 : alignment == .right ? point.x - width : point.x
        (text as NSString).draw(in: CGRect(x: x, y: point.y, width: width, height: 11), withAttributes: attributes)
    }

    func draw() {
        PlatformColor.white.setFill()
        PlatformGraphics.fill(bounds)
        var area = bounds.insetBy(dx: 8, dy: 8)
        let heading = chart.headingLayout(width: bounds.width, height: bounds.height)
        if let heading {
            area.origin.y += heading.inset
            area.size.height = max(0, area.height - heading.inset)
        }
        let isRound = chart.kind == .pie || chart.kind == .doughnut
        let names = chart.surface?.ranges ?? (isRound ? chart.categories : chart.series.map(\.name))
        let legend = chart.legendLayout(width: bounds.width, height: bounds.height)
        if let position = chart.legend, let legend {
            switch position {
            case .left, .right, .topRight:
                area.size.width -= legend.inset
                if position == .left { area.origin.x += legend.inset }
            case .top, .bottom:
                area.size.height -= legend.inset
                if position == .top { area.origin.y += legend.inset }
            }
        }
        if let layout = chart.titleLayout(width: bounds.width, height: bounds.height, legendInset: legend?.inset ?? 0) {
            area = CGRect(x: layout.x, y: layout.y, width: layout.width, height: layout.height)
            for label in layout.labels {
                let title = label.title
                let font = title.bold ? PlatformFont.boldSystemFont(ofSize: title.size) : PlatformFont.systemFont(ofSize: title.size)
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ObjectRenderer.color(title.color)]
                let text = title.text as NSString
                let size = text.size(withAttributes: attributes)
                context.saveGState()
                context.translateBy(x: label.x, y: label.y)
                context.rotate(by: title.rotation * .pi / 180)
                context.scaleBy(x: min(1, label.width / max(1, size.width)), y: 1)
                text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2), withAttributes: attributes)
                context.restoreGState()
            }
        }
        switch chart.kind {
        case .pie, .doughnut: drawPie(in: area)
        case .surface: drawSurface(in: area)
        case .radar: drawRadar(in: area)
        case .bubble, .scatter: drawMarkers(in: area)
        default:
            if chart.surface != nil { drawSurface(in: area) } else { drawAxes(in: area) }
        }
        if let legend { drawLegend(names, layout: legend, round: isRound) }
        if let heading { drawHeading(heading) }
    }

    private func chartFont(_ text: ChartSpec.ChartText) -> PlatformFont {
        var style = RunStyle()
        style.fontName = text.family.isEmpty ? nil : text.family
        style.fontSize = Int((text.size * 2).rounded())
        style.isBold = text.bold
        style.isItalic = text.italic
        return Typography.font(for: style, styles: StyleSheet())
    }

    private func drawHeading(_ layout: ChartSpec.HeadingLayout) {
        let box = PlatformBezierPath(rect: CGRect(x: layout.x, y: layout.y, width: layout.width, height: layout.height))
        if let fill = layout.fill {
            ObjectRenderer.color(fill).setFill()
            box.fill()
        }
        if let border = layout.border, layout.borderWidth > 0 {
            ObjectRenderer.color(border).setStroke()
            box.lineWidth = layout.borderWidth
            box.stroke()
        }
        var top = layout.y + (layout.height - layout.lines.reduce(0.0) { $0 + $1.advance }) / 2
        for line in layout.lines {
            let text = NSMutableAttributedString(string: "")
            for run in line.runs {
                text.append(NSAttributedString(string: run.value, attributes: [
                    .font: chartFont(run.font), .foregroundColor: ObjectRenderer.color(run.font.color),
                ]))
            }
            let size = text.size()
            let advance = line.advance
            context.saveGState()
            context.translateBy(x: layout.x + layout.width / 2, y: top + advance / 2)
            context.scaleBy(x: min(1, max(1, layout.width - 6) / max(1, size.width)), y: 1)
            text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
            context.restoreGState()
            top += advance
        }
    }

    private func legendColor(_ index: Int, round: Bool) -> PlatformColor {
        if let surface = chart.surface { return ObjectRenderer.color(surface.colors[index]) }
        return round ? sliceColor(index) : seriesColor(index)
    }

    private func drawLegend(_ names: [String], layout: ChartSpec.LegendLayout, round: Bool) {
        let box = PlatformBezierPath(rect: CGRect(x: layout.x, y: layout.y, width: layout.width, height: layout.height))
        if let fill = layout.fill {
            ObjectRenderer.color(fill).setFill()
            box.fill()
        }
        if let border = layout.border, layout.borderWidth > 0 {
            ObjectRenderer.color(border).setStroke()
            box.lineWidth = layout.borderWidth
            box.stroke()
        }
        for entry in layout.entries {
            let index = entry.index
            legendColor(index, round: round).setFill()
            let text = entry.text
            let height = max(11, ceil(text.size * 1.4))
            let rect = CGRect(x: entry.x, y: entry.y + (height - 7) / 2, width: 7, height: 7)
            let gradient = round ? chart.series.first?.gradient(at: index) : chart.kind != .surface ? chart.series[index].gradient : nil
            paint(PlatformBezierPath(rect: rect), gradient: gradient)
            let font = chartFont(text)
            let frame = CGRect(x: entry.x + 10, y: entry.y, width: max(1, entry.width - 10), height: height)
            (names[index] as NSString).draw(in: frame, withAttributes: [.font: font, .foregroundColor: ObjectRenderer.color(text.color)])
        }
    }

    /// A pie's slice: its own colour, else the palette's.
    private func sliceColor(_ index: Int) -> PlatformColor {
        ObjectRenderer.color(chart.series.first?.pointColorsHex[index] ?? Self.palette[index % Self.palette.count])
    }

    /// A radar chart: a spoke for each category, a ring for each step, and each series a closed line.
    private func drawRadar(in area: CGRect) {
        let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
        guard count > 2 else { return }
        let (top, step) = scale(for: chart.series.flatMap(\.values).max() ?? 0)
        let center = CGPoint(x: area.midX, y: area.midY + 4)
        let radius = max(1, min(area.width, area.height) / 2 - 14)
        func point(_ index: Int, _ fraction: CGFloat) -> CGPoint {
            let angle = CGFloat(index) / CGFloat(count) * 2 * .pi - .pi / 2
            return CGPoint(x: center.x + cos(angle) * radius * fraction, y: center.y + sin(angle) * radius * fraction)
        }
        PlatformColor(white: 0.85, alpha: 1).setStroke()
        var value = step
        while value <= top + step / 2 {
            let ring = PlatformBezierPath()
            ring.move(to: point(0, CGFloat(value / top)))
            (1..<count).forEach { ring.addLine(to: point($0, CGFloat(value / top))) }
            ring.close()
            ring.lineWidth = 0.5
            ring.stroke()
            value += step
        }
        for index in 0..<count {
            PlatformColor(white: 0.85, alpha: 1).setStroke()
            let spoke = PlatformBezierPath()
            spoke.move(to: center)
            spoke.addLine(to: point(index, 1))
            spoke.lineWidth = 0.5
            spoke.stroke()
            if index < chart.categories.count {
                let outer = point(index, 1)
                let below = outer.y >= center.y
                label(chart.categories[index], at: CGPoint(x: outer.x, y: below ? outer.y + 2 : outer.y - 12))
            }
        }
        for (seriesIndex, series) in chart.series.enumerated() {
            let path = PlatformBezierPath()
            for (index, value) in series.values.prefix(count).enumerated() {
                let location = point(index, CGFloat(max(0, value) / top))
                if index == 0 { path.move(to: location) } else { path.addLine(to: location) }
            }
            path.close()
            seriesColor(seriesIndex).setStroke()
            path.lineWidth = 2
            if !series.hideLine { paint(path, gradient: series.gradient, stroke: true) }
            if series.symbol != nil {
                for (index, value) in series.values.prefix(count).enumerated() {
                    drawSymbol(seriesIndex, index: index, at: point(index, CGFloat(max(0, value) / top)))
                }
            }
        }
        drawDataLabels(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius), within: area)
    }

    private func tickWidth(_ labels: [String], in area: CGRect) -> CGFloat {
        let measured = labels.map { ($0 as NSString).size(withAttributes: [.font: labelFont]).width }.max() ?? 0
        return max(26, min(area.width / 4, ceil(measured) + 2))
    }

    private func drawLinePath(_ index: Int, in plot: CGRect) {
        let series = chart.series[index]
        guard let commands = series.linePath, !commands.isEmpty else { return }
        let path = PlatformBezierPath()
        for command in commands {
            func point(_ i: Int) -> CGPoint {
                CGPoint(x: plot.minX + command[i] * plot.width, y: plot.maxY - command[i + 1] * plot.height)
            }
            if command.count == 2 { path.move(to: point(0)) }
            else if command.count == 6 { path.addCurve(to: point(4), controlPoint1: point(0), controlPoint2: point(2)) }
        }
        seriesColor(index).setStroke()
        path.lineWidth = 2
        paint(path, gradient: series.gradient, stroke: true)
    }

    private func drawSymbol(_ i: Int, index: Int, at center: CGPoint) {
        let series = chart.series[i]
        let style = series.pointSymbols[index] ?? series.symbol ?? ChartSpec.PointSymbol()
        guard style.name != "none" else { return }
        let radius = style.size / 2
        if let picture = style.picture {
            let key = picture.id as NSString
            if let image = pictures.object(forKey: key) ?? PlatformImage(data: picture.data) {
                pictures.setObject(image, forKey: key)
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: style.size, height: style.size)
                #if canImport(UIKit)
                image.draw(in: rect)
                #else
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                #endif
                return
            }
        }
        let color = ObjectRenderer.color(series.pointColorsHex[index], fallback: seriesColor(i))
        let path: PlatformBezierPath
        let vertices = style.vertices
        if vertices.isEmpty {
            path = PlatformBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: style.size, height: style.size))
        } else {
            path = PlatformBezierPath()
            for (j, vertex) in vertices.enumerated() {
                let point = CGPoint(x: center.x + radius * vertex[0], y: center.y + radius * vertex[1])
                if j == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.close()
        }
        if !style.hollow {
            ObjectRenderer.color(style.fill, fallback: color).setFill()
            paint(path, gradient: style.fill == nil ? series.gradient(at: index) : nil)
        }
        if style.stroke > 0 {
            ObjectRenderer.color(style.outline, fallback: color).setStroke()
            path.lineWidth = style.stroke
            path.stroke()
        }
    }

    private func drawMarkers(in area: CGRect) {
        let tickWidth = tickWidth(chart.yTickLabels, in: area)
        guard !chart.xTicks.isEmpty, !chart.yTicks.isEmpty else { return }
        let unit = min(area.width, area.height) / 12
        var padding = max(3, unit * (chart.series.flatMap(\.markers).map(\.size).max() ?? 0))
        for series in chart.series where chart.kind == .scatter {
            for style in Array(series.pointSymbols.values) + [series.symbol].compactMap({ $0 }) where style.name != "none" {
                padding = max(padding, (style.size + style.stroke) / 2)
            }
        }
        let plot = CGRect(x: area.minX + tickWidth + 4 + padding, y: area.minY + padding,
                          width: area.width - tickWidth - 16 - 2 * padding, height: area.height - 16 - 2 * padding)
        guard plot.size.width > 0, plot.size.height > 0 else { return }
        let grid = PlatformBezierPath()
        for (i, fraction) in chart.xTickPositions.enumerated() {
            let x = plot.minX + plot.width * fraction
            grid.move(to: CGPoint(x: x, y: plot.minY))
            grid.addLine(to: CGPoint(x: x, y: plot.maxY))
            label(chart.xTickLabels.indices.contains(i) ? chart.xTickLabels[i] : Self.format(chart.xTicks[i]),
                  at: CGPoint(x: x, y: area.maxY - 12), width: plot.width / CGFloat(max(1, chart.xTicks.count - 1)))
        }
        for (i, fraction) in chart.yTickPositions.enumerated() {
            let y = plot.maxY - plot.height * fraction
            grid.move(to: CGPoint(x: plot.minX, y: y))
            grid.addLine(to: CGPoint(x: plot.maxX, y: y))
            label(chart.yTickLabels.indices.contains(i) ? chart.yTickLabels[i] : Self.format(chart.yTicks[i]), at: CGPoint(x: area.minX + tickWidth, y: y - 5), alignment: .right, width: tickWidth)
        }
        PlatformColor(white: 0.85, alpha: 1).setStroke()
        grid.lineWidth = 0.5
        grid.stroke()
        for (i, series) in chart.series.enumerated() {
            let strokes = PlatformBezierPath()
            for s in series.segments where s.count == 4 {
                strokes.move(to: CGPoint(x: plot.minX + s[0] * plot.width, y: plot.maxY - s[1] * plot.height))
                strokes.addLine(to: CGPoint(x: plot.minX + s[2] * plot.width, y: plot.maxY - s[3] * plot.height))
            }
            seriesColor(i).setStroke()
            strokes.stroke()
            drawLinePath(i, in: plot)
            for marker in series.markers {
                let radius = unit * marker.size
                let color = series.pointColorsHex[marker.index].map { ObjectRenderer.color($0) } ?? seriesColor(i)
                color.withAlphaComponent(0.8).setFill()
                let x = plot.minX + plot.width * marker.x
                let y = plot.maxY - plot.height * marker.y
                if chart.kind == .scatter {
                    drawSymbol(i, index: marker.index, at: CGPoint(x: x, y: y))
                    continue
                }
                let circle = PlatformBezierPath(ovalIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
                paint(circle, gradient: series.gradient(at: marker.index))
            }
        }
        drawDataLabels(in: plot, within: area)
    }

    private func drawPie(in area: CGRect) {
        let radii = chart.ringRadii
        let diameter = chart.hasOutsideLabels ? min(area.width * 0.66, area.height * 0.86) : min(area.width, area.height)
        let outer = diameter / 2
        let center = CGPoint(x: area.midX, y: area.midY)
        let faces = chart.pieFaces
        if !faces.isEmpty {
            let aspect = chart.pieSplit?.aspect ?? 1
            let height = chart.hasOutsideLabels ? diameter : min(area.width / aspect, area.height)
            let plot = CGRect(x: center.x - height * aspect / 2, y: center.y - height / 2, width: height * aspect, height: height)
            if let split = chart.pieSplit {
                ObjectRenderer.color(split.color).setStroke()
                for line in split.lines {
                    let path = PlatformBezierPath()
                    path.move(to: CGPoint(x: plot.minX + plot.width * line[0], y: plot.minY + plot.height * line[1]))
                    path.addLine(to: CGPoint(x: plot.minX + plot.width * line[2], y: plot.minY + plot.height * line[3]))
                    path.lineWidth = split.lineWidth
                    path.stroke()
                }
            }
            for face in faces {
                let series = chart.series[face.ring]
                let color = ObjectRenderer.color(series.pointColorsHex[face.index] ?? Self.palette[face.index % Self.palette.count])
                let path = PlatformBezierPath()
                for i in stride(from: 0, to: face.points.count, by: 2) {
                    let p = CGPoint(x: plot.minX + plot.width * face.points[i], y: plot.minY + plot.height * face.points[i + 1])
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                path.close()
                color.setFill()
                if face.shade > 0 {
                    path.fill()
                    PlatformColor.black.withAlphaComponent(face.shade).setFill()
                    paint(path, gradient: face.points.count > 8 ? ChartSpec.pieShading : nil, in: plot)
                } else {
                    paint(path, gradient: series.gradient(at: face.index), in: plot)
                    PlatformColor.white.setStroke()
                    path.lineWidth = 1
                    path.stroke()
                }
            }
            drawDataLabels(in: plot, within: area)
            return
        }
        func clear(_ radius: CGFloat) {
            PlatformColor.white.setFill()
            PlatformBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
        }
        for ring in chart.series.indices.reversed() where ring == 0 || !radii.isEmpty {
            let radius = radii.isEmpty ? outer : outer * radii[ring + 1]
            let series = chart.series[ring]
            let values = series.values.map { max(0, $0) }
            let total = values.reduce(0, +)
            if !radii.isEmpty { clear(radius) }
            guard total > 0 else { continue }
            var angle = -CGFloat.pi / 2
            for (index, value) in values.enumerated() where value > 0 {
                let sweep = CGFloat(value / total) * 2 * .pi
                let path = PlatformBezierPath()
                path.move(to: center)
                path.addArc(withCenter: center, radius: radius, startAngle: angle, endAngle: angle + sweep, clockwise: true)
                path.close()
                ObjectRenderer.color(series.pointColorsHex[index] ?? Self.palette[index % Self.palette.count]).setFill()
                let frame = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
                paint(path, gradient: series.gradient(at: index), in: frame)
                PlatformColor.white.setStroke()
                path.lineWidth = 1
                path.stroke()
                angle += sweep
            }
        }
        if let hole = radii.first { clear(outer * hole) }
        drawDataLabels(in: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2), within: area)
    }

    private func drawDataLabels(in plot: CGRect, within area: CGRect) {
        guard area.width > 8, area.height > 12 else { return }
        for item in chart.positionedLabels(width: bounds.width, height: bounds.height) {
            let lines = item.text.split(whereSeparator: \.isNewline).prefix(4).map(String.init)
            let measured = lines.map { ($0 as NSString).size(withAttributes: [.font: labelFont]).width }.max() ?? 0
            let width = min(area.width, ceil(measured) + 6)
            let height = CGFloat(lines.count * 10 + 2)
            let x = plot.minX + item.x * plot.width + CGFloat(item.dx) * (width / 2 + 2)
            let y = plot.minY + item.y * plot.height + CGFloat(item.dy) * (height / 2 + 2)
            let left = max(area.minX, min(area.maxX - width, (item.edgeX ? bounds.minX : x - width / 2) + item.shiftX))
            let top = max(area.minY, min(area.maxY - height, (item.edgeY ? bounds.minY : y - height / 2) + item.shiftY))
            if let leader = item.leader {
                let sx = plot.minX + leader.x * plot.width, sy = plot.minY + leader.y * plot.height
                let path = PlatformBezierPath()
                path.move(to: CGPoint(x: sx, y: sy))
                path.addLine(to: CGPoint(x: max(left, min(left + width, sx)), y: max(top, min(top + height, sy))))
                ObjectRenderer.color(leader.color).setStroke()
                path.lineWidth = leader.width
                path.stroke()
            }
            PlatformColor(white: 1, alpha: 0.88).setFill()
            PlatformGraphics.fill(CGRect(x: left, y: top, width: width, height: min(height, area.height)))
            for (i, line) in lines.enumerated() where top + CGFloat(i * 10 + 10) <= area.maxY {
                label(line, at: CGPoint(x: left + width / 2, y: top + CGFloat(i * 10 + 1)), width: width - 2)
            }
        }
    }

    /// A round number of steps from zero to past the largest value.
    private func scale(for maximum: Double) -> (top: Double, step: Double) {
        guard maximum > 0 else { return (1, 0.2) }
        let rough = maximum / 5
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1.0, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= rough } ?? rough
        return (ceil(maximum / step) * step, step)
    }

    private func drawSurface(in area: CGRect) {
        guard let surface = chart.surface else { return }
        let plot = area.insetBy(dx: min(24, area.width * 0.12), dy: min(17, area.height * 0.12))
        guard plot.width > 0, plot.height > 0 else { return }
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: plot.minX + plot.width * x, y: plot.minY + plot.height * y)
        }
        let colors = surface.colors.map { ObjectRenderer.color($0) }
        for mark in surface.marks {
            let path = PlatformBezierPath()
            path.move(to: point(mark.points[0], mark.points[1]))
            for i in stride(from: 2, to: mark.points.count, by: 2) {
                path.addLine(to: point(mark.points[i], mark.points[i + 1]))
            }
            colors[mark.band].setStroke()
            if mark.points.count > 4 {
                path.close()
                colors[mark.band].setFill()
                let gradient = chart.kind != .surface && chart.series.indices.contains(mark.band) ? chart.series[mark.band].gradient : nil
                paint(path, gradient: gradient)
                path.lineWidth = 0.4
            }
            path.stroke()
        }
        for item in surface.labels {
            var position = point(item.x, item.y)
            position.y -= 5
            label(item.text, at: position, width: 44)
        }
    }

    private func drawAxes(in area: CGRect) {
        let count = max(chart.categories.count, chart.series.map(\.values.count).max() ?? 0)
        guard count > 0 else { return }
        let maximum = chart.isStacked
            ? (0..<count).map { index in chart.series.reduce(0) { $0 + max(0, $1.values.indices.contains(index) ? $1.values[index] : 0) } }.max() ?? 0
            : chart.series.flatMap(\.values).max() ?? 0
        let (top, step) = scale(for: maximum)
        let horizontal = chart.kind == .bar
        let primaryWidth = tickWidth(chart.yTickLabels, in: area)
        let secondaryWidth = tickWidth(chart.secondaryTickLabels, in: area)
        let left = horizontal ? 50 : primaryWidth + 2
        let right = chart.secondaryTicks.isEmpty ? (chart.categoriesOnTicks ? min(20, area.width / 8) : 0) : secondaryWidth + 4
        let plot = CGRect(x: area.minX + left, y: area.minY + 4,
                          width: area.width - left - right - 4, height: area.height - 18)
        guard plot.width > 0, plot.height > 0 else { return }
        // Gridlines and their values.
        PlatformColor(white: 0.85, alpha: 1).setStroke()
        var ticks = chart.yTicks
        if ticks.isEmpty {
            for index in 0...10 where Double(index) * step <= top + step / 2 { ticks.append(Double(index) * step) }
        }
        func tick(_ value: Double, percent: Bool) -> String {
            percent ? Self.format(value * 100) + "%" : Self.format(value)
        }
        for (index, value) in ticks.enumerated() {
            let fraction = chart.yTickPositions.indices.contains(index) ? chart.yTickPositions[index] : value / top
            let path = PlatformBezierPath()
            if horizontal {
                let x = plot.minX + plot.width * fraction
                path.move(to: CGPoint(x: x, y: plot.minY))
                path.addLine(to: CGPoint(x: x, y: plot.maxY))
                label(chart.yTickLabels.indices.contains(index) ? chart.yTickLabels[index] : tick(value, percent: chart.percentAxis), at: CGPoint(x: x, y: plot.maxY + 3))
            } else {
                let y = plot.maxY - plot.height * fraction
                path.move(to: CGPoint(x: plot.minX, y: y))
                path.addLine(to: CGPoint(x: plot.maxX, y: y))
                label(chart.yTickLabels.indices.contains(index) ? chart.yTickLabels[index] : tick(value, percent: chart.percentAxis), at: CGPoint(x: plot.minX - 3, y: y - 5), alignment: .right, width: primaryWidth)
            }
            // Drawing a label leaves its own colour set, so the line's is set each time.
            PlatformColor(white: 0.85, alpha: 1).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
        for (index, fraction) in chart.secondaryTickPositions.enumerated() {
            let y = plot.maxY - plot.height * fraction
            let text = chart.secondaryTickLabels.indices.contains(index) ? chart.secondaryTickLabels[index]
                : tick(chart.secondaryTicks[index], percent: chart.secondaryPercentAxis)
            label(text, at: CGPoint(x: plot.maxX + 3, y: y - 5), alignment: .left, width: secondaryWidth)
        }
        let band = (horizontal ? plot.height : plot.width) / CGFloat(count)
        func center(_ index: Int, offset: Double = 0) -> CGFloat {
            chart.categoryPosition(index, count: count, offset: offset) * (horizontal ? plot.height : plot.width)
        }
        let interval = chart.categoryLabelInterval
        for index in 0..<count where index < chart.categories.count && interval > 0 && index.isMultiple(of: interval) {
            if horizontal {
                label(chart.categories[index], at: CGPoint(x: plot.minX - 3, y: plot.minY + center(index) - 5),
                      alignment: .right, width: 46)
            } else {
                label(chart.categories[index], at: CGPoint(x: plot.minX + center(index), y: plot.maxY + 3),
                      width: band)
            }
        }
        func position(_ value: Double) -> CGFloat { CGFloat(value / top) }
        // Columns first, then areas and lines over them, as a combined chart draws them.
        let columns = chart.series.indices.filter { kind(of: $0) == .column || kind(of: $0) == .bar }
        if !columns.isEmpty {
            let seriesCount = CGFloat(chart.isStacked ? 1 : columns.count)
            let defaultWidth = 0.7 / max(1, seriesCount)
            var stacks = Array(repeating: 0.0, count: count)
            for (order, seriesIndex) in columns.enumerated() {
                let series = chart.series[seriesIndex]
                let barWidth = band * (series.barWidth ?? defaultWidth)
                let offset = series.barWidth != nil ? series.barOffset : chart.isStacked ? 0 : (Double(order) + 0.5) * defaultWidth - 0.35
                for (index, value) in series.values.enumerated() where index < count {
                    (series.pointColorsHex[index].map { ObjectRenderer.color($0) } ?? seriesColor(seriesIndex)).setFill()
                    let base = chart.isStacked ? stacks[index] : 0
                    let start = center(index, offset: offset) - barWidth / 2
                    let span = series.spans.indices.contains(index) ? series.spans[index] : [position(base), position(base + value)]
                    let length = abs(span[1] - span[0])
                    let rect = horizontal
                        ? CGRect(x: plot.minX + plot.width * min(span[0], span[1]), y: plot.minY + start,
                                 width: plot.width * length, height: barWidth)
                        : CGRect(x: plot.minX + start, y: plot.maxY - plot.height * max(span[0], span[1]),
                                 width: barWidth, height: plot.height * length)
                    if let gradient = series.gradient(at: index) {
                        paint(PlatformBezierPath(rect: rect), gradient: gradient)
                    } else {
                        PlatformGraphics.fill(rect)
                    }
                    stacks[index] += max(0, value)
                }
            }
        }
        for candle in chart.candles {
            let x = plot.minX + center(candle.index)
            let width = band * candle.width
            let close = plot.maxY - plot.height * candle.close
            let wick = PlatformBezierPath()
            wick.move(to: CGPoint(x: x, y: plot.maxY - plot.height * candle.high))
            wick.addLine(to: CGPoint(x: x, y: plot.maxY - plot.height * candle.low))
            if candle.open == nil || candle.open == candle.close {
                wick.move(to: CGPoint(x: candle.open == nil ? x : x - width / 2, y: close))
                wick.addLine(to: CGPoint(x: x + width / 2, y: close))
            }
            PlatformColor(white: 0.2, alpha: 1).setStroke()
            wick.stroke()
            if let value = candle.open, value != candle.close {
                let open = plot.maxY - plot.height * value
                let body = PlatformBezierPath(rect: CGRect(x: x - width / 2, y: min(open, close), width: width, height: abs(open - close)))
                ObjectRenderer.color(candle.fill).setFill()
                body.fill()
                body.stroke()
            }
        }
        let others = chart.series.indices.filter { !columns.contains($0) && kind(of: $0) != .stock }.sorted { kind(of: $0) == .area && kind(of: $1) != .area }
        for seriesIndex in others {
            let series = chart.series[seriesIndex]
            let kind = kind(of: seriesIndex)
            let points = series.values.enumerated().map { index, value in
                let fraction = series.spans.indices.contains(index) ? series.spans[index][1] : position(value)
                return CGPoint(x: plot.minX + center(index), y: plot.maxY - plot.height * fraction)
            }
            guard let first = points.first else { continue }
            let path = PlatformBezierPath()
            if series.linePath == nil {
                path.move(to: first)
                points.dropFirst().forEach(path.addLine)
            }
            let color = seriesColor(seriesIndex)
            if kind == .area {
                for index in points.indices.reversed() {
                    let base = series.spans.indices.contains(index) ? series.spans[index][0] : 0
                    path.addLine(to: CGPoint(x: points[index].x, y: plot.maxY - plot.height * base))
                }
                path.close()
                color.withAlphaComponent(0.65).setFill()
                paint(path, gradient: series.gradient)
            } else if series.linePath != nil {
                drawLinePath(seriesIndex, in: plot)
            } else if kind == .line && !series.hideLine {
                color.setStroke()
                path.lineWidth = 2
                paint(path, gradient: series.gradient, stroke: true)
            }
            for (index, point) in points.enumerated() where kind != .area && !series.missing.contains(index) {
                drawSymbol(seriesIndex, index: index, at: point)
            }
        }
        let annotations = PlatformBezierPath()
        func location(_ category: Double, _ value: Double) -> CGPoint {
            horizontal ? CGPoint(x: plot.minX + plot.width * value, y: plot.minY + plot.height * category)
                : CGPoint(x: plot.minX + plot.width * category, y: plot.maxY - plot.height * value)
        }
        for series in chart.series {
            for segment in series.segments where segment.count == 4 {
                annotations.move(to: location(segment[0], segment[1]))
                annotations.addLine(to: location(segment[2], segment[3]))
            }
        }
        PlatformColor(white: 0.2, alpha: 1).setStroke()
        annotations.lineWidth = 1
        annotations.stroke()
        PlatformColor.gray.setStroke()
        let axis = PlatformBezierPath()
        axis.move(to: CGPoint(x: plot.minX, y: plot.minY))
        axis.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        axis.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        axis.lineWidth = 0.75
        axis.stroke()
        drawDataLabels(in: plot, within: CGRect(x: plot.minX, y: area.minY, width: plot.width, height: plot.maxY - area.minY))
    }

    private static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }
}

extension ShapePattern {
    func draw(in rect: CGRect, context: CGContext, scheme: ColorScheme) {
        guard let tile = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let foreground = AdaptiveColor.platformColor(hex: foregroundHex, for: scheme, isText: true) ?? .black
        let background = AdaptiveColor.platformColor(hex: backgroundHex, for: scheme, isText: false) ?? .white
        tile.setFillColor(background.cgColor)
        tile.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        tile.setFillColor(foreground.cgColor)
        for (index, bit) in cells.enumerated() where bit == "1" {
            tile.fill(CGRect(x: index % 8, y: 7 - index / 8, width: 1, height: 1))
        }
        guard let image = tile.makeImage() else { return }
        context.saveGState()
        context.clip(to: rect)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: rect.minX, y: rect.minY, width: 6, height: 6), byTiling: true)
        context.restoreGState()
    }
}
#endif
