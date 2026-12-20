import LibrettoEngine
import UIKit

/// A zoomable column of pages, with the document's one text view laid over
/// them so its text falls on the pages' printable areas.
final class PagedDocumentView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Space between pages, and around the column.
    static let pageGap: CGFloat = 20
    private static let inset: CGFloat = 16

    let scrollView = UIScrollView()
    private let canvas = UIView()
    private let textView: UITextView
    private var pageViews: [PageBackgroundView] = []
    /// What floats in front of each page's text, over the text view.
    private var frontViews: [FloatsView] = []

    private var geometry: PageGeometry?
    private var pages = 0
    private var texts = WordDocumentHeaderFooter()
    private var headers: HeaderFooterRenderer?
    private var notes = PageNotes()
    private var floats: [Int: [PageLayoutManager.PlacedFloat]] = [:]
    private var lineNumbers: [Int: [PageLayoutManager.LineNumberMark]] = [:]
    /// Until the user pinches, the pages are kept fitted to the width.
    private var fitsWidth = true
    private var lastWidth: CGFloat = 0
    /// The pages run under the keyboard; they scroll clear of it.
    private lazy var keyboard = KeyboardOverlap(view: self)

    init(textView: UITextView) {
        self.textView = textView
        super.init(frame: .zero)
        backgroundColor = .secondarySystemBackground

        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .automatic
        scrollView.maximumZoomScale = 4
        scrollView.accessibilityIdentifier = "pages"
        addSubview(scrollView)
        scrollView.addSubview(canvas)
        canvas.addSubview(textView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedMargin(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        canvas.addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: - Pages

    func update(
        geometry: PageGeometry, pages: Int, texts: WordDocumentHeaderFooter, context: RenderContext,
        notes: PageNotes = PageNotes(),
        floats: [Int: [PageLayoutManager.PlacedFloat]] = [:], lineNumbers: [Int: [PageLayoutManager.LineNumberMark]] = [:]
    ) {
        let changed = geometry != self.geometry
        let restyled = headers.map { !$0.matches(context) } ?? true
        if restyled || texts != self.texts { headers = HeaderFooterRenderer(context: context) }
        guard changed || restyled || pages != self.pages || texts != self.texts || notes != self.notes
            || floats != self.floats || lineNumbers != self.lineNumbers
        else { return }
        self.lineNumbers = lineNumbers
        self.geometry = geometry
        self.pages = pages
        self.texts = texts
        self.notes = notes
        self.floats = floats
        if changed { fitsWidth = true }

        while pageViews.count < pages {
            let page = PageBackgroundView()
            canvas.insertSubview(page, belowSubview: textView)
            pageViews.append(page)
            let front = FloatsView(behindText: false)
            canvas.insertSubview(front, aboveSubview: textView)
            frontViews.append(front)
        }
        while pageViews.count > pages {
            pageViews.removeLast().removeFromSuperview()
            frontViews.removeLast().removeFromSuperview()
        }
        layoutCanvas()
    }

    private var unzoomedSize: CGSize {
        guard let geometry else { return .zero }
        return CGSize(
            width: geometry.widestPage + Self.inset * 2,
            height: geometry.totalHeight(pages: pages) + Self.inset * 2
        )
    }

    private func layoutCanvas() {
        guard let geometry else { return }
        let size = unzoomedSize
        let zoom = scrollView.zoomScale
        canvas.bounds = CGRect(origin: .zero, size: size)
        canvas.center = CGPoint(x: size.width * zoom / 2, y: size.height * zoom / 2)
        scrollView.contentSize = CGSize(width: size.width * zoom, height: size.height * zoom)

        for (index, page) in pageViews.enumerated() {
            page.frame = geometry.pageFrame(index).offsetBy(dx: Self.inset, dy: Self.inset)
            page.configure(texts, page: index, of: pages, shape: geometry.shape(index), headers: headers)
            page.configureNotes(notes.byPage[index] ?? [], height: notes.heights[index] ?? 0, top: notes.tops[index],
                                separator: notes.separators[index], shape: geometry.shape(index))
            page.configureFloats(floats[index] ?? [])
            page.configureLineNumbers(lineNumbers[index] ?? [], shape: geometry.shape(index))
            frontViews[index].frame = page.frame
            frontViews[index].floats = floats[index] ?? []
        }
        textView.frame = CGRect(
            x: Self.inset + geometry.textLeft, y: Self.inset + geometry.margins.top,
            width: geometry.contentWidth, height: max(1, geometry.totalHeight(pages: pages) - geometry.margins.top)
        )
        updateZoomLimits()
        centerContent()
    }

    private func updateZoomLimits() {
        let width = unzoomedSize.width
        guard width > 0, bounds.width > 0 else { return }
        // Fitted, but never blown up past actual size on a wide screen.
        let fit = min(1, bounds.width / width)
        scrollView.minimumZoomScale = fit * 0.5
        if fitsWidth, abs(scrollView.zoomScale - fit) > 0.001 {
            scrollView.zoomScale = fit
        }
    }

    private func centerContent() {
        let horizontal = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
        if scrollView.contentInset.left != horizontal {
            scrollView.contentInset.left = horizontal
            scrollView.contentInset.right = horizontal
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            fitsWidth = true
            updateZoomLimits()
        }
        centerContent()
        let keyboardInset = keyboard.contentInset(for: scrollView)
        if scrollView.contentInset.bottom != keyboardInset {
            scrollView.contentInset.bottom = keyboardInset
            scrollView.verticalScrollIndicatorInsets.bottom = keyboardInset
        }
    }

    // MARK: - Scrolling

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        fitsWidth = false
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
    }

    /// Brings a rect of the text view into view, above the keyboard.
    func scrollToVisible(_ rect: CGRect) {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite else { return }
        let target = textView.convert(rect, to: scrollView).insetBy(dx: -8, dy: -32)
        // Measured against what the insets leave showing, the keyboard's among them.
        let insets = scrollView.adjustedContentInset
        let visible = scrollView.bounds.inset(by: insets)
        var offset = scrollView.contentOffset
        if target.maxX > visible.maxX { offset.x += target.maxX - visible.maxX }
        if target.minX < visible.minX { offset.x -= visible.minX - target.minX }
        if target.maxY > visible.maxY { offset.y += target.maxY - visible.maxY }
        if target.minY < visible.minY { offset.y -= visible.minY - target.minY }
        let size = scrollView.contentSize
        offset.x = min(max(offset.x, -insets.left), max(-insets.left, size.width + insets.right - scrollView.bounds.width))
        offset.y = min(max(offset.y, -insets.top), max(-insets.top, size.height + insets.bottom - scrollView.bounds.height))
        scrollView.contentOffset = offset
    }

    /// A tap in a page's margin puts the caret on the nearest text.
    @objc private func tappedMargin(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: textView)
        let clamped = CGPoint(
            x: min(max(point.x, 0), textView.bounds.width), y: min(max(point.y, 0), textView.bounds.height)
        )
        guard let position = textView.closestPosition(to: clamped) else { return }
        textView.selectedTextRange = textView.textRange(from: position, to: position)
        if !textView.isFirstResponder { textView.becomeFirstResponder() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = touch.view else { return true }
        return !view.isDescendant(of: textView)
    }
}

/// A page's footnotes, under a short rule.
private final class NotesView: UIView {
    var separator: PageNotes.Separator? {
        didSet { if separator != oldValue { setNeedsDisplay() } }
    }
    var notes: [NSAttributedString] = [] {
        didSet { if notes != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        PageLayoutManager.drawNotes(notes, separator: separator, in: bounds, color: .label)
    }
}

/// A page's floating pictures, behind its text or in front of it, where they are on the page.
private final class FloatsView: UIView {
    let behindText: Bool
    var floats: [PageLayoutManager.PlacedFloat] = [] {
        didSet { if floats != oldValue { setNeedsDisplay() } }
    }

    init(behindText: Bool) {
        self.behindText = behindText
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        // Touches go through to the text, as they do to the page.
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        for placed in floats where placed.behindText == behindText && placed.frame.intersects(rect) {
            placed.image.drawUpright(in: placed.frame)
        }
    }
}

/// A page's header and footer, drawn as the document formats them.
private final class HeadersView: UIView {
    struct Content: Equatable {
        var texts: WordDocumentHeaderFooter
        var page: Int
        var count: Int
        var shape: PageGeometry.Shape
    }

    private var content: Content?
    private var renderer: HeaderFooterRenderer?

    init() {
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ content: Content, with renderer: HeaderFooterRenderer?) {
        guard renderer !== self.renderer || content != self.content else { return }
        self.content = content
        self.renderer = renderer
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let content else { return }
        renderer?.draw(content.texts, page: content.page, of: content.count, shape: content.shape)
    }
}

/// The lines a section draws around its pages, and the numbers beside its lines.
private final class PageBordersView: UIView {
    var borders: (PageBorders, PageGeometry.Shape)? {
        didSet { setNeedsDisplay() }
    }
    var lineNumbers: ([PageLayoutManager.LineNumberMark], PageGeometry.Shape)? {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        if let (marks, shape) = lineNumbers {
            PageLayoutManager.drawLineNumbers(marks, shape: shape, color: .secondaryLabel.resolvedColor(with: traitCollection))
        }
        guard let (borders, shape) = borders else { return }
        PageBorderDrawing.draw(
            borders, shape: shape, scheme: traitCollection.userInterfaceStyle == .dark ? .dark : .light,
            automatic: .label.resolvedColor(with: traitCollection)
        )
    }
}

final class PageBackgroundView: UIView {
    private let bordersView = PageBordersView()
    private let headersView = HeadersView()
    private let notesView = NotesView()
    private let behindView = FloatsView(behindText: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 2)
        addSubview(bordersView)
        addSubview(behindView)
        addSubview(headersView)
        addSubview(notesView)
    }

    func configureLineNumbers(_ marks: [PageLayoutManager.LineNumberMark], shape: PageGeometry.Shape) {
        let numbers = marks.isEmpty ? nil : (marks, shape)
        if bordersView.lineNumbers.map({ $0.0 != marks || $0.1 != shape }) ?? (numbers != nil) {
            bordersView.lineNumbers = numbers
        }
    }

    func configureFloats(_ floats: [PageLayoutManager.PlacedFloat]) {
        behindView.frame = bounds
        behindView.floats = floats
    }

    func configureNotes(_ notes: [NSAttributedString], height: CGFloat, top: CGFloat?,
                        separator: PageNotes.Separator?, shape: PageGeometry.Shape) {
        notesView.isHidden = notes.isEmpty
        notesView.notes = notes
        notesView.separator = separator
        notesView.frame = CGRect(
            x: shape.margins.left, y: top ?? (shape.margins.top + shape.contentHeight - height),
            width: shape.contentWidth, height: height
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func configure(
        _ texts: WordDocumentHeaderFooter, page: Int, of count: Int, shape: PageGeometry.Shape, headers: HeaderFooterRenderer?
    ) {
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
        bordersView.frame = bounds
        let borders = texts.pageBorders(forPage: page)
        if bordersView.borders.map({ $0.0 != borders || $0.1 != shape }) ?? (borders != nil) {
            bordersView.borders = borders.map { ($0, shape) }
        }
        headersView.frame = bounds
        headersView.show(HeadersView.Content(texts: texts, page: page, count: count, shape: shape), with: headers)
    }
}
