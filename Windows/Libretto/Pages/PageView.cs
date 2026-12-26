using System.Numerics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Libretto.Engine;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Svg;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.UI;

namespace Libretto.Pages;

public readonly record struct Position(Paragraph Paragraph, int Offset);

/// The document drawn in pages and typed in: the counterpart of the web app's
/// `pages.js` and `code.js`, laying the engine's blocks out with DirectWrite.
public sealed partial class PageView : Grid
{
    const float PX = ParagraphBox.PX;

    readonly EngineClient engine;
    readonly CanvasControl canvas = new();
    readonly ScrollBar vertical = new() { Orientation = Orientation.Vertical, IndicatorMode = ScrollingIndicatorMode.MouseIndicator, HorizontalAlignment = HorizontalAlignment.Right };
    readonly ScrollBar horizontal = new() { Orientation = Orientation.Horizontal, IndicatorMode = ScrollingIndicatorMode.MouseIndicator, VerticalAlignment = VerticalAlignment.Bottom, Visibility = Visibility.Collapsed };
    readonly TextBox input = new()
    {
        Width = 4, MinWidth = 0, MinHeight = 0, Height = 20, Padding = new Thickness(0), BorderThickness = new Thickness(0), Opacity = 0,
        HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, IsSpellCheckEnabled = false,
        IsTabStop = true, AcceptsReturn = false, TextWrapping = TextWrapping.NoWrap,
    };
    readonly TextPainter painter = new();
    readonly DispatcherTimer blink = new() { Interval = TimeSpan.FromMilliseconds(530) };
    readonly DispatcherTimer syncTimer = new() { Interval = TimeSpan.FromMilliseconds(300) };
    Dictionary<(string Id, string? Svg), CanvasBitmap?> pictures = new();

    DocModel? doc;
    public IReadOnlyList<string> FontChanges { get; private set; } = Array.Empty<string>();
    PageLayout? layout;
    List<Paragraph> flat = new();
    Dictionary<Paragraph, int> flatIndex = new();
    Position anchor, focus;
    float zoom = 1;
    double scrollX, scrollY;
    bool dark, caretOn = true, focused, busy;
    float? goalX;
    Color accent = Color.FromArgb(255, 0x29, 0x6B, 0xDB);

    public event Action? SelectionChanged;
    public event Action? Edited;
    public event Action? PagesChanged;
    public event Action<float>? ZoomChanged;
    public event Action<Point>? MenuRequested;
    public event Func<Windows.System.VirtualKey, bool, bool, bool>? ShortcutPressed;
    public event Action<string>? Failed;

    public bool IsCode => doc?.IsCode == true;
    public bool HasDocument => doc != null;
    public float Zoom => zoom;
    public int PageCount => layout?.Pages.Count ?? 1;
    public int LineCount => flat.Count;

    public PageView(EngineClient engine)
    {
        this.engine = engine;
        Children.Add(canvas);
        Children.Add(input);
        Children.Add(vertical);
        Children.Add(horizontal);
        typeof(UIElement).GetProperty("ProtectedCursor", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)
            ?.SetValue(canvas, InputSystemCursor.Create(InputSystemCursorShape.IBeam));
        canvas.Draw += (_, args) => Draw(args.DrawingSession);
        canvas.SizeChanged += (_, _) => { if (IsCode) Relayout(); else UpdateScrollBars(); };
        canvas.PointerPressed += OnPointerPressed;
        canvas.PointerMoved += OnPointerMoved;
        canvas.PointerReleased += OnPointerReleased;
        canvas.PointerWheelChanged += OnWheel;
        canvas.RightTapped += (_, e) => MenuRequested?.Invoke(e.GetPosition(this));
        vertical.ValueChanged += (_, e) => { scrollY = e.NewValue; canvas.Invalidate(); PlaceInput(); };
        horizontal.ValueChanged += (_, e) => { scrollX = e.NewValue; canvas.Invalidate(); PlaceInput(); };
        blink.Tick += (_, _) => { caretOn = !caretOn; if (focused && IsCollapsed) canvas.Invalidate(); };
        syncTimer.Tick += (_, _) => { syncTimer.Stop(); _ = Flush(); };
        painter.PictureSource = PictureFor;
        BindInput();
        SetDark(false);
    }

    public void SetDark(bool isDark)
    {
        dark = isDark;
        painter.Dark = dark;
        painter.TextColor = dark ? Color.FromArgb(255, 0xF4, 0xF4, 0xF4) : Color.FromArgb(255, 0, 0, 0);
        painter.SelectionColor = Color.FromArgb(dark ? (byte)130 : (byte)80, accent.R, accent.G, accent.B);
        painter.RevisionColor = dark ? Color.FromArgb(255, 0xFF, 0x8A, 0x80) : Color.FromArgb(255, 0xC6, 0x28, 0x28);
        canvas.ClearColor = CanvasColor;
        if (IsCode) _ = Highlight();
        canvas.Invalidate();
    }

    Color CanvasColor => IsCode
        ? (dark ? Color.FromArgb(255, 0x1E, 0x1E, 0x1E) : Color.FromArgb(255, 0xFF, 0xFF, 0xFF))
        : (dark ? Color.FromArgb(255, 0x26, 0x26, 0x26) : Color.FromArgb(255, 0xE8, 0xE8, 0xE8));

    // MARK: - Loading

    /// Draws the document again from the engine, keeping the selection where it was.
    public async Task Refresh(bool keepSelection = true)
    {
        var info = await engine.Call("info");
        var isText = info.Ok && info.Result.TryGetProperty("isText", out var text) && text.ValueKind == JsonValueKind.True;
        (string, int, int, string, int, int)? selection = keepSelection && doc != null && doc.IsCode == isText ? Remembered() : null;
        var keepScroll = keepSelection && doc != null && doc.IsCode == isText;
        DocModel next;
        if (isText)
        {
            var result = await engine.Call("text");
            if (!result.Ok) return;
            next = CodeModel(result.Result.GetProperty("text").GetString() ?? "");
        }
        else
        {
            var result = await engine.Call("render");
            if (!result.Ok) return;
            next = DocModel.Parse(result.Result);
            if (doc != null && !doc.IsCode) Reuse(doc, next);
        }
        FontChanges = next.Looks.Select(look =>
        {
            if (look.Stack is not { Length: > 1 } stack || stack[0] != '"') return null;
            var end = stack.IndexOf('"', 1);
            if (end < 2) return null;
            var requested = stack[1..end];
            var family = look.Family ?? "Segoe UI";
            return requested.Equals(family, StringComparison.OrdinalIgnoreCase)
                ? null : Loc.T("Notice.MissingFonts.Item", requested, family);
        }).OfType<string>().Distinct().ToList();
        doc = next;
        pendingLength = 0;
        pendingPatch = null;
        canvas.ClearColor = CanvasColor;
        Index();
        PlaceComments();
        if (selection is { } kept) Restore(kept);
        else anchor = focus = new Position(flat[0], 0);
        if (!keepScroll) scrollX = scrollY = 0;
        Relayout();
        FindAgain();
        if (isText) await Highlight();
        SelectionChanged?.Invoke();
    }

    static DocModel CodeModel(string text)
    {
        var model = new DocModel { IsCode = true };
        model.Looks.Add(new RunLook { Family = Fonts.Resolve("\"Cascadia Mono\", \"Consolas\", monospace"), Size = 10.5 });
        foreach (var line in text.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n'))
        {
            var paragraph = new Paragraph { Id = Guid.NewGuid().ToString(), Container = model.Blocks };
            if (line.Length > 0) paragraph.Runs.Add(new Run { Text = line });
            model.Blocks.Add(paragraph);
        }
        return model;
    }

    /// Keeps the layout of paragraphs the engine drew the same as before.
    static void Reuse(DocModel old, DocModel next)
    {
        var known = new Dictionary<string, Paragraph>();
        foreach (var paragraph in old.Flatten()) if (paragraph.Box != null && !paragraph.Dirty) known.TryAdd(paragraph.Id, paragraph);
        foreach (var paragraph in next.Flatten())
        {
            if (!known.TryGetValue(paragraph.Id, out var before) || before.Box == null) continue;
            if (Signature(old, before) != Signature(next, paragraph)) continue;
            paragraph.Box = before.Box;
            paragraph.Box.Paragraph = paragraph;
            for (var index = 0; index < paragraph.Box.Spans.Count && index < paragraph.Runs.Count; index++) paragraph.Box.Spans[index].Run = paragraph.Runs[index];
        }
    }

    static string Signature(DocModel model, Paragraph paragraph)
    {
        var builder = new StringBuilder(paragraph.Look.Raw).Append('|').Append(paragraph.Label).Append('|').Append(paragraph.Bullet?.Id);
        if (paragraph.Label != null) builder.Append(model.Looks[Math.Clamp(paragraph.LabelStyle, 0, model.Looks.Count - 1)].Key);
        foreach (var run in paragraph.Runs)
        {
            builder.Append('\u0001').Append((int)run.Kind).Append(run.Text).Append('\u0002').Append(run.Revision).Append(run.Picture?.Id)
                .Append(run.Picture?.Width).Append(model.Looks[Math.Clamp(run.Style, 0, model.Looks.Count - 1)].Key);
        }
        return builder.ToString();
    }

    void Index()
    {
        flat = doc!.Flatten();
        flatIndex = new Dictionary<Paragraph, int>(flat.Count);
        for (var index = 0; index < flat.Count; index++) flatIndex[flat[index]] = index;
    }

    (string Anchor, int AnchorOffset, int AnchorIndex, string Focus, int FocusOffset, int FocusIndex) Remembered() =>
        (anchor.Paragraph.Id, anchor.Offset, flatIndex.GetValueOrDefault(anchor.Paragraph), focus.Paragraph.Id, focus.Offset, flatIndex.GetValueOrDefault(focus.Paragraph));

    void Restore((string Anchor, int AnchorOffset, int AnchorIndex, string Focus, int FocusOffset, int FocusIndex) kept)
    {
        Position Find(string id, int offset, int index)
        {
            var paragraph = flat.FirstOrDefault(candidate => candidate.Id == id) ?? flat[Math.Clamp(index, 0, flat.Count - 1)];
            return new Position(paragraph, Math.Clamp(offset, 0, paragraph.Length));
        }
        anchor = Find(kept.Anchor, kept.AnchorOffset, kept.AnchorIndex);
        focus = Find(kept.Focus, kept.FocusOffset, kept.FocusIndex);
    }

    // MARK: - Layout

    void Relayout()
    {
        if (doc == null) return;
        layout = new PageLayout(doc, CanvasDevice.GetSharedDevice(), (float)Math.Max(200, canvas.ActualWidth / zoom));
        UpdateScrollBars();
        PlaceInput();
        canvas.Invalidate();
        PagesChanged?.Invoke();
    }

    void UpdateScrollBars()
    {
        if (layout == null) return;
        var viewHeight = canvas.ActualHeight;
        var viewWidth = canvas.ActualWidth;
        var maxY = Math.Max(0, layout.Height * zoom - viewHeight);
        var maxX = IsCode ? 0 : Math.Max(0, (layout.Width + PageLayout.Gap * 2) * zoom - viewWidth);
        scrollY = Math.Clamp(scrollY, 0, maxY);
        scrollX = Math.Clamp(scrollX, 0, maxX);
        vertical.Maximum = maxY;
        vertical.ViewportSize = viewHeight;
        vertical.LargeChange = viewHeight * 0.9;
        vertical.SmallChange = 48;
        vertical.Value = scrollY;
        vertical.Visibility = maxY > 0 ? Visibility.Visible : Visibility.Collapsed;
        horizontal.Maximum = maxX;
        horizontal.ViewportSize = viewWidth;
        horizontal.Value = scrollX;
        horizontal.Visibility = maxX > 0 ? Visibility.Visible : Visibility.Collapsed;
        canvas.Invalidate();
    }

    float OriginX
    {
        get
        {
            if (layout == null || IsCode) return 0;
            var width = (layout.Width + PageLayout.Gap * 2) * zoom;
            var slack = canvas.ActualWidth - width;
            return (float)(slack > 0 ? slack / 2 + PageLayout.Gap * zoom : PageLayout.Gap * zoom - scrollX);
        }
    }

    Vector2 ToDocument(Point point) => new((float)((point.X - OriginX) / zoom), (float)((point.Y + scrollY) / zoom));

    public void SetZoom(float value)
    {
        value = Math.Clamp(value, 0.25f, 4f);
        if (Math.Abs(value - zoom) < 0.001f) return;
        var centre = (scrollY + canvas.ActualHeight / 2) / zoom;
        zoom = value;
        scrollY = centre * zoom - canvas.ActualHeight / 2;
        if (IsCode) Relayout();
        else
        {
            UpdateScrollBars();
            PlaceInput();
        }
        ZoomChanged?.Invoke(zoom);
    }

    // MARK: - Drawing

    void Draw(CanvasDrawingSession session)
    {
        if (layout == null || doc == null) return;
        session.Transform = Matrix3x2.CreateScale(zoom) * Matrix3x2.CreateTranslation(OriginX, (float)-scrollY);
        var top = (float)(scrollY / zoom);
        var bottom = (float)((scrollY + canvas.ActualHeight) / zoom);
        var collapsed = IsCollapsed;
        var pageColor = dark ? Color.FromArgb(255, 0x16, 0x16, 0x16) : Color.FromArgb(255, 255, 255, 255);
        var pageBorder = dark ? Color.FromArgb(255, 0x52, 0x52, 0x52) : Color.FromArgb(255, 0xC6, 0xC6, 0xC6);

        for (var pageIndex = 0; pageIndex < layout.Pages.Count; pageIndex++)
        {
            var page = layout.Pages[pageIndex];
            if (page.Top + page.Height < top || page.Top > bottom) continue;
            if (!doc.IsCode)
            {
                session.FillRectangle(page.X, page.Top, page.Width, page.Height, pageColor);
                session.DrawRectangle(page.X, page.Top, page.Width, page.Height, pageBorder, 1 / zoom);
            }
            DrawPage(session, page, pageIndex, painter, dark, top, bottom, onScreen: true);
        }
        if (collapsed && focused && caretOn && CaretRect(focus) is { } caret)
        {
            session.FillRectangle((float)caret.X, (float)caret.Y, Math.Max(1.5f / zoom, (float)caret.Width), Math.Max(1.5f / zoom, (float)caret.Height), painter.TextColor);
        }
    }

    /// Draws what is on a page: on screen with the selection and what is found, on paper without.
    void DrawPage(CanvasDrawingSession session, PageInfo page, int pageIndex, TextPainter with, bool isDark, float top, float bottom, bool onScreen)
    {
        var (start, end) = Ordered();
        var startIndex = flatIndex.GetValueOrDefault(start.Paragraph);
        var endIndex = flatIndex.GetValueOrDefault(end.Paragraph);
        var collapsed = IsCollapsed || !onScreen;
        if (!doc!.IsCode) DrawMargins(session, page, pageIndex, isDark, with);
        foreach (var decoration in page.Decorations)
        {
            if (decoration.Rotation.IsIdentity && (decoration.Rect.Bottom < top || decoration.Rect.Top > bottom)) continue;
            var original = session.Transform;
            session.Transform = decoration.Rotation * original;
            ParagraphBox.DrawDecoration(session, decoration, isDark);
            session.Transform = original;
        }
        foreach (var set in page.Floats) if (set.Behind) with.DrawPicture(session, set.Picture, set.Rect);
        foreach (var placement in page.Placements)
        {
            if (placement.TableRotation.IsIdentity &&
                ((placement.CellBounds?.Bottom ?? placement.Bottom) < top || (placement.CellBounds?.Top ?? placement.Top) > bottom)) continue;
            var transform = session.Transform;
            if (!placement.TableRotation.IsIdentity) session.Transform = placement.TableRotation * transform;
            using var clip = placement.CellBounds is { } cell ? session.CreateLayer(1, cell) : null;
            if (clip != null) session.Transform = placement.Rotation * transform;
            (int, int)? selection = null;
            var paragraph = placement.Box.Paragraph;
            if (!placement.RepeatedHeader && !collapsed && flatIndex.TryGetValue(paragraph, out var index) && index >= startIndex && index <= endIndex)
            {
                selection = (index == startIndex ? start.Offset : 0, index == endIndex ? end.Offset : paragraph.Length + 1);
            }
            if (onScreen && commentRanges.Count > 0) DrawComments(session, placement);
            if (onScreen && matches.Count > 0) DrawMatches(session, placement);
            placement.Box.Draw(session, with, placement.X, placement.Top, placement.FirstLine, placement.LineCount, selection);
            if (clip != null) session.Transform = transform;
            if (doc.IsCode && placement.FirstLine == 0 && flatIndex.TryGetValue(paragraph, out var line)) DrawLineNumber(session, placement, line + 1, isDark);
        }
        foreach (var set in page.Floats)
        {
            if (!set.Behind) with.DrawPicture(session, set.Picture, set.Rect);
            if (!collapsed && flatIndex.TryGetValue(set.Paragraph, out var index) && index >= startIndex && index <= endIndex
                && (index > startIndex || set.Offset >= start.Offset) && (index < endIndex || set.Offset < end.Offset))
            {
                session.DrawRectangle(set.Rect, accent, 2);
            }
        }
    }

    /// The floating picture under a point; one behind the text is left to the text over it.
    FloatPlacement? FloatAt(Vector2 point)
    {
        if (layout == null) return null;
        foreach (var page in layout.Pages)
        {
            for (var index = page.Floats.Count - 1; index >= 0; index--)
            {
                var set = page.Floats[index];
                if (!set.Behind && set.Rect.Contains(new Point(point.X, point.Y)) && flatIndex.ContainsKey(set.Paragraph)) return set;
            }
        }
        return null;
    }

    void DrawLineNumber(CanvasDrawingSession session, Placement placement, int number, bool dark)
    {
        using var format = new CanvasTextFormat
        {
            FontFamily = doc!.Looks[0].Family ?? "Consolas", FontSize = (float)doc.Looks[0].Size * PX * 0.9f,
            HorizontalAlignment = CanvasHorizontalAlignment.Right, WordWrapping = CanvasWordWrapping.NoWrap,
        };
        var color = dark ? Color.FromArgb(255, 0x85, 0x85, 0x85) : Color.FromArgb(255, 0x9A, 0x9A, 0x9A);
        session.DrawText(number.ToString(), new Rect(0, placement.Top + 1, placement.X - 14, placement.Box.LineHeight[0]), color, format);
    }

    static void DrawPageBorders(CanvasDrawingSession session, PageInfo page, Section setup, bool dark)
    {
        if (setup.Borders.Count == 0 || (setup.BorderDisplay == "firstPage" && !page.FirstOfSection)
            || (setup.BorderDisplay == "notFirstPage" && page.FirstOfSection)) return;

        float Inset(string key, double margin)
        {
            var space = setup.Borders.TryGetValue(key, out var line) ? line.Space + line.Width / 2 : 0;
            return (setup.FromPageEdge ? space : (float)margin - space) * PX;
        }
        var left = page.X + Inset("l", page.LeftMargin);
        var right = page.X + page.Width - Inset("r", page.RightMargin);
        var top = page.Top + Inset("t", setup.Top);
        var bottom = page.Top + page.Height - Inset("b", setup.Bottom);
        if (left >= right || top >= bottom) return;
        foreach (var (key, line) in setup.Borders)
        {
            var width = line.Width * PX;
            if (width <= 0) continue;
            using var stroke = new CanvasStrokeStyle
            {
                DashStyle = line.Style.Contains("dot") ? CanvasDashStyle.Dot :
                    line.Style.Contains("dash") ? CanvasDashStyle.Dash : CanvasDashStyle.Solid,
            };
            void Draw(float offset, float thickness)
            {
                var x = key == "l" ? left : right;
                var y = key == "t" ? top : bottom;
                if (key is "t" or "b") session.DrawLine(left, y + offset, right, y + offset, line.Color.For(dark), thickness, stroke);
                else session.DrawLine(x + offset, top, x + offset, bottom, line.Color.For(dark), thickness, stroke);
            }
            if (line.Style.StartsWith("double") || line.Style.StartsWith("thinthick") || line.Style.StartsWith("thickthin"))
            {
                Draw(-width / 3, Math.Max(0.5f * PX, width / 3));
                Draw(width / 3, Math.Max(0.5f * PX, width / 3));
            }
            else Draw(0, width);
        }
    }

    static void DrawWatermark(CanvasDrawingSession session, Section.Watermark mark, PageInfo page)
    {
        using var format = new CanvasTextFormat { FontSize = 100, WordWrapping = CanvasWordWrapping.NoWrap };
        if (mark.Font.Length > 0) format.FontFamily = mark.Font;
        using var label = new CanvasTextLayout(session, mark.Text, format, 0, 0);
        var bounds = label.DrawBounds;
        if (bounds.Width <= 0 || bounds.Height <= 0) return;
        var original = session.Transform;
        session.Transform = Matrix3x2.CreateScale((mark.Width > 0 ? mark.Width : 360) * PX / (float)bounds.Width,
                (mark.Height > 0 ? mark.Height : 120) * PX / (float)bounds.Height)
            * Matrix3x2.CreateRotation(mark.Angle * MathF.PI / 180)
            * Matrix3x2.CreateTranslation(page.X + page.Width / 2, page.Top + page.Height / 2) * original;
        session.DrawTextLayout(label, (float)(-bounds.X - bounds.Width / 2), (float)(-bounds.Y - bounds.Height / 2), mark.Ink);
        session.Transform = original;
    }

    static void DrawMarginContent(CanvasDrawingSession session, TextPainter painter, PageInfo content, float x, float y, bool dark)
    {
        var original = session.Transform;
        var translated = Matrix3x2.CreateTranslation(x - content.X, y - content.Top) * original;
        session.Transform = translated;
        foreach (var item in content.Decorations) ParagraphBox.DrawDecoration(session, item, dark);
        foreach (var set in content.Floats) if (set.Behind) painter.DrawPicture(session, set.Picture, set.Rect);
        foreach (var line in content.Placements)
        {
            using var clip = line.CellBounds is { } cell ? session.CreateLayer(1, cell) : null;
            if (clip != null) session.Transform = line.Rotation * translated;
            line.Box.Draw(session, painter, line.X, line.Top, line.FirstLine, line.LineCount, null);
            session.Transform = translated;
        }
        foreach (var set in content.Floats) if (!set.Behind) painter.DrawPicture(session, set.Picture, set.Rect);
        session.Transform = original;
    }

    void DrawMargins(CanvasDrawingSession session, PageInfo page, int index, bool dark, TextPainter with)
    {
        if (doc!.Sections.Count == 0) return;
        var setup = doc.Sections[Math.Min(page.Section, doc.Sections.Count - 1)];
        DrawPageBorders(session, page, setup, dark);
        var kind = page.FirstOfSection && setup.TitlePage ? "first" : doc.EvenAndOdd && index % 2 == 1 ? "even" : "default";
        var color = dark ? Color.FromArgb(255, 0xA8, 0xA8, 0xA8) : Color.FromArgb(255, 0x52, 0x52, 0x52);
        if (page.Notes.Count > 0)
        {
            using var format = new CanvasTextFormat { FontSize = 10 * PX, WordWrapping = CanvasWordWrapping.Wrap };
            var x = page.X + (float)page.LeftMargin * PX;
            var width = (float)(setup.Width - page.LeftMargin - page.RightMargin) * PX;
            float y = page.Top + page.Height - (float)setup.Bottom * PX - page.NoteHeight;
            if (page.Beneath)
            {
                float bottom = page.Top + (float)setup.Top * PX;
                foreach (var p in page.Placements) bottom = Math.Max(bottom, (float)(p.CellBounds?.Bottom ?? p.Bottom));
                foreach (var item in page.Decorations) bottom = Math.Max(bottom, (float)item.Rect.Bottom);
                y = Math.Min(bottom, y);
            }
            y += 6 * PX;
            if (page.RuleWidth > 0) session.DrawLine(x, y, x + page.RuleWidth, y, color, 0.5f * PX);
            y += 6 * PX;
            foreach (var note in page.Notes)
            {
                session.DrawText(note.Text, new Rect(x, y, width, note.Height), color, format);
                y += note.Height;
            }
        }
        if (page.LineNumbers.Count > 0)
        {
            using var numbers = new CanvasTextFormat
            {
                FontSize = 9 * PX, WordWrapping = CanvasWordWrapping.NoWrap,
                HorizontalAlignment = CanvasHorizontalAlignment.Right, VerticalAlignment = CanvasVerticalAlignment.Center,
            };
            foreach (var mark in page.LineNumbers)
            {
                numbers.HorizontalAlignment = mark.RightToLeft ? CanvasHorizontalAlignment.Left : CanvasHorizontalAlignment.Right;
                var x = mark.RightToLeft ? mark.Edge : page.X;
                var width = (mark.RightToLeft ? page.X + page.Width : mark.Edge) - x;
                if (width > 0) session.DrawText(mark.Number.ToString(), new Rect(x, mark.Y, width, mark.Height), color, numbers);
            }
        }
        var watermark = setup.Headers.GetValueOrDefault(kind)?.Mark ?? setup.Footers.GetValueOrDefault(kind)?.Mark;
        if (watermark != null) DrawWatermark(session, watermark, page);
        foreach (var (parts, footer) in new[] { (setup.Headers, false), (setup.Footers, true) })
        {
            if (!parts.TryGetValue(kind, out var part)) continue;
            string Resolve(string source)
            {
                if (!source.Contains('{')) return source;
                var result = source.Replace("{PAGE}", FormatNumber(page.Number, setup.NumberFormat)).Replace("{NUMPAGES}", layout!.Pages.Count.ToString());
                if (result.Contains("{SECTIONPAGES}")) result = result.Replace("{SECTIONPAGES}", layout.Pages.Count(p => p.Section == page.Section).ToString());
                foreach (var reference in part.References) result = result.Replace(reference.Token, RunningTitle(reference, index));
                return result;
            }
            var x = page.X + (float)page.LeftMargin * PX;
            var width = (float)(setup.Width - page.LeftMargin - page.RightMargin) * PX;
            if (part.Blocks.ValueKind == JsonValueKind.Array && part.Blocks.GetArrayLength() > 0)
            {
                if (!page.Margins.TryGetValue(footer, out var content))
                {
                    var model = doc.MarginContent(part, width / PX, setup.Height, Resolve);
                    content = new PageLayout(model, CanvasDevice.GetSharedDevice(), width).Pages[0];
                    page.Margins[footer] = content;
                }
                var bottom = content.Placements.Select(p => (float)(p.CellBounds?.Bottom ?? p.Bottom)).DefaultIfEmpty(content.Top).Max();
                var y = footer ? page.Top + page.Height - (float)setup.FooterDistance * PX - (bottom - content.Top)
                    : page.Top + (float)setup.HeaderDistance * PX;
                DrawMarginContent(session, with, content, x, y, dark);
                continue;
            }
            var text = Resolve(part.Text);
            using var format = new CanvasTextFormat
            {
                FontSize = 10 * PX, WordWrapping = CanvasWordWrapping.Wrap,
                HorizontalAlignment = part.Align switch
                {
                    "center" => CanvasHorizontalAlignment.Center, "right" => CanvasHorizontalAlignment.Right, _ => CanvasHorizontalAlignment.Left,
                },
                VerticalAlignment = footer ? CanvasVerticalAlignment.Bottom : CanvasVerticalAlignment.Top,
            };
            var rect = footer
                ? new Rect(x, page.Top + page.Height - (float)setup.Bottom * PX, width, (float)(setup.Bottom - setup.FooterDistance) * PX)
                : new Rect(x, page.Top + (float)setup.HeaderDistance * PX, width, Math.Max(12, (float)(setup.Top - setup.HeaderDistance) * PX));
            if (rect.Height < 8) rect.Height = 14 * PX;
            session.DrawText(text, rect, color, format);
        }
    }

    string RunningTitle(Section.StyleReference reference, int index)
    {
        if (layout == null) return "";
        string? current = null, preceding = null;
        for (int i = 0; i < layout.Pages.Count; i++)
        {
            foreach (var placement in layout.Pages[i].Placements)
            {
                if (placement.RepeatedHeader) continue;
                var paragraph = placement.Box.Paragraph;
                if (placement.FirstLine != 0 || !(string.Equals(paragraph.StyleId, reference.Style, StringComparison.OrdinalIgnoreCase)
                    || (paragraph.Heading > 0 && paragraph.Heading.ToString() == reference.Style))) continue;
                if (i < index) preceding = paragraph.Text;
                else if (i > index) return current ?? preceding ?? paragraph.Text;
                else if (current == null || reference.Last) current = paragraph.Text;
            }
            if (i == index && (current != null || preceding != null)) break;
        }
        return current ?? preceding ?? "";
    }

    static string FormatNumber(int number, string? format) => format switch
    {
        "lowerRoman" => Roman(number).ToLowerInvariant(),
        "upperRoman" => Roman(number),
        "lowerLetter" => Letters(number).ToLowerInvariant(),
        "upperLetter" => Letters(number),
        _ => number.ToString(),
    };

    static string Roman(int value)
    {
        (int, string)[] table = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")];
        var result = new StringBuilder();
        foreach (var (amount, numeral) in table)
        {
            while (value >= amount)
            {
                result.Append(numeral);
                value -= amount;
            }
        }
        return result.ToString();
    }

    static string Letters(int value) => new((char)('A' + (value - 1) % 26), (value - 1) / 26 + 1);

    /// Lets go of the pictures of the document before, whose IDs another document can use for its own.
    public void ForgetPictures()
    {
        pictures = new();
        loading.Clear();
    }

    CanvasBitmap? PictureFor(Picture picture)
    {
        if (picture.Id == null) return null;
        var key = (picture.Id, picture.SvgId);
        if (pictures.TryGetValue(key, out var bitmap)) return bitmap;
        pictures[key] = null;
        loading[key] = LoadPicture(key, picture);
        return null;
    }

    /// Every picture in the document, read: paper has no second pass to draw one that arrives late.
    public async Task LoadPictures()
    {
        if (doc == null) return;
        var paragraphs = doc.Flatten();
        foreach (var setup in doc.Sections)
            foreach (var part in setup.Headers.Values.Concat(setup.Footers.Values))
                paragraphs.AddRange(doc.MarginContent(part, setup.Width, setup.Height, value => value).Flatten());
        foreach (var paragraph in paragraphs)
            if (paragraph.Bullet is Picture bullet) PictureFor(bullet);
        void Preload(Picture item)
        {
            PictureFor(item);
            if (item.Chart == null) return;
            foreach (var series in item.Chart.AllSeries)
            {
                if (series.Symbol?.Image is Picture image) PictureFor(image);
                foreach (var marker in series.Symbols.Values)
                    if (marker.Image is Picture point) PictureFor(point);
            }
        }
        foreach (var run in paragraphs.SelectMany(paragraph => paragraph.Runs))
            if (run.Picture is Picture picture)
            {
                Preload(picture);
                if (picture.Shapes != null)
                    foreach (var shape in picture.Shapes)
                        if (shape.Media is Picture member) Preload(member);
            }
        await Task.WhenAll(loading.Values.ToArray());
        loading.Clear();
    }

    readonly Dictionary<(string Id, string? Svg), Task> loading = new();

    async Task LoadPicture((string Id, string? Svg) key, Picture picture)
    {
        var device = CanvasDevice.GetSharedDevice();
        var pictures = this.pictures;
        if (key.Svg is string vector && CanvasSvgDocument.IsSupported(device))
        {
            CanvasRenderTarget? target = null;
            try
            {
                var source = await engine.Call("media", new JsonObject { ["id"] = vector });
                if (source.Ok && source.Payload != null)
                {
                    using var stream = new MemoryStream(source.Payload).AsRandomAccessStream();
                    using var svg = await CanvasSvgDocument.LoadAsync(device, stream);
                    float width = Math.Clamp((float)picture.Width * PX, 1, 2048);
                    float height = Math.Clamp((float)picture.Height * PX, 1, 2048);
                    target = new CanvasRenderTarget(device, width, height, 192);
                    using (var session = target.CreateDrawingSession())
                    {
                        session.Clear(Color.FromArgb(0, 0, 0, 0));
                        session.DrawSvg(svg, new Size(width, height));
                    }
                    pictures[key] = target;
                    canvas.Invalidate();
                    return;
                }
            }
            catch (Exception)
            {
                target?.Dispose();
            }
        }
        var result = await engine.Call("media", new JsonObject { ["id"] = key.Id });
        if (!result.Ok || result.Payload == null) return;
        try
        {
            using var stream = new MemoryStream(result.Payload).AsRandomAccessStream();
            pictures[key] = await CanvasBitmap.LoadAsync(device, stream);
            canvas.Invalidate();
        }
        catch
        {
            // A kind of picture Windows can't read, such as EMF: its box stays empty.
        }
    }

    // MARK: - Places

    public bool IsCollapsed => anchor == focus;

    (Position Start, Position End) Ordered()
    {
        var a = flatIndex.GetValueOrDefault(anchor.Paragraph);
        var f = flatIndex.GetValueOrDefault(focus.Paragraph);
        return a < f || (a == f && anchor.Offset <= focus.Offset) ? (anchor, focus) : (focus, anchor);
    }

    Placement? PlacementOf(Position position)
    {
        if (layout == null || position.Paragraph.Box == null || !layout.Placed.TryGetValue(position.Paragraph, out var list)) return null;
        var line = position.Paragraph.Box.LineOf(position.Offset);
        foreach (var placement in list) if (line >= placement.FirstLine && line < placement.FirstLine + placement.LineCount) return placement;
        return list.Count > 0 ? list[^1] : null;
    }

    /// The caret's place among the pages.
    Rect? CaretRect(Position position)
    {
        if (PlacementOf(position) is not { } placement) return null;
        var box = placement.Box;
        var caret = box.Caret(position.Offset);
        var start = new Vector2(placement.X + box.TextX + caret.X, placement.Top + caret.Top - box.LineTop[placement.FirstLine]);
        if (placement.CellBounds == null) return new Rect(start.X, start.Y, 1, caret.Height);
        var a = Vector2.Transform(start, placement.Rotation);
        var b = Vector2.Transform(start + new Vector2(0, caret.Height), placement.Rotation);
        return new Rect(Math.Min(a.X, b.X), a.Y, caret.Height, 1);
    }

    Position? PositionAt(Vector2 point)
    {
        if (layout == null) return null;
        PageInfo? page = null;
        var nearest = float.MaxValue;
        foreach (var candidate in layout.Pages)
        {
            var distance = point.Y < candidate.Top ? candidate.Top - point.Y : point.Y > candidate.Top + candidate.Height ? point.Y - candidate.Top - candidate.Height : 0;
            if (distance < nearest)
            {
                nearest = distance;
                page = candidate;
            }
        }
        if (page == null) return null;
        Placement? best = null;
        var bestScore = float.MaxValue;
        foreach (var placement in page.Placements)
        {
            if (placement.RepeatedHeader || !flatIndex.ContainsKey(placement.Box.Paragraph)) continue;
            if (placement.CellBounds is { } bounds)
            {
                var hit = Matrix3x2.Invert(placement.TableRotation, out var inverse) ? Vector2.Transform(point, inverse) : point;
                if (!bounds.Contains(new Point(hit.X, hit.Y))) continue;
                if (best?.CellBounds == null) bestScore = float.MaxValue;
            }
            else if (best?.CellBounds != null) continue;
            var local = placement.Local(point);
            var vertical = local.Y < placement.Top ? placement.Top - local.Y : local.Y > placement.Bottom ? local.Y - placement.Bottom : 0;
            var right = placement.X + placement.Box.Width;
            var sideways = local.X < placement.X ? placement.X - local.X : local.X > right ? local.X - right : 0;
            var score = vertical * 1000 + sideways;
            if (score < bestScore)
            {
                bestScore = score;
                best = placement;
            }
        }
        if (best == null) return null;
        point = best.Local(point);
        var box = best.Box;
        var last = best.FirstLine + best.LineCount - 1;
        var y = point.Y - best.Top + box.LineTop[best.FirstLine];
        y = Math.Clamp(y, box.LineTop[best.FirstLine] + 0.5f, box.LineTop[last] + box.LineHeight[last] - 0.5f);
        return new Position(box.Paragraph, box.Hit(point.X - best.X - box.TextX, y));
    }

    void Reveal()
    {
        if (CaretRect(focus) is not { } caret) return;
        var top = caret.Y * zoom;
        var bottom = (caret.Y + caret.Height) * zoom;
        const double margin = 28;
        if (top - margin < scrollY) scrollY = Math.Max(0, top - margin);
        else if (bottom + margin > scrollY + canvas.ActualHeight) scrollY = bottom + margin - canvas.ActualHeight;
        UpdateScrollBars();
    }

    void PlaceInput()
    {
        if (CaretRect(focus) is not { } caret) return;
        var description = focus.Paragraph.RunAt(focus.Offset)?.Picture?.Alt ?? "";
        if (AutomationProperties.GetHelpText(input) != description) AutomationProperties.SetHelpText(input, description);
        var x = caret.X * zoom + OriginX;
        var y = caret.Y * zoom - scrollY;
        input.Height = Math.Max(12, caret.Height * zoom);
        input.FontSize = Math.Max(8, caret.Height * zoom * 0.7);
        input.Margin = new Thickness(Math.Clamp(x, 0, Math.Max(0, ActualWidth - 8)), Math.Clamp(y, 0, Math.Max(0, ActualHeight - input.Height)), 0, 0);
    }

    /// The page the caret is on, counting from 1.
    public int CurrentPage => PlacementOf(focus)?.Page + 1 ?? 1;

    public (int Line, int Column) LineColumn => (flatIndex.GetValueOrDefault(focus.Paragraph) + 1, focus.Offset + 1);

    public void FocusEditor() => input.Focus(FocusState.Programmatic);

    // MARK: - Pointer

    bool dragging;
    DateTime lastClick;
    Point lastClickPoint;
    int clicks;

    void OnPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(canvas);
        FocusEditor();
        if (!point.Properties.IsLeftButtonPressed)
        {
            // A right click inside the selection keeps it for the menu.
            if (IsCollapsed && PositionAt(ToDocument(point.Position)) is { } place) MoveTo(place, false);
            return;
        }
        if (FloatAt(ToDocument(point.Position)) is { } picked)
        {
            SettleComposition();
            anchor = new Position(picked.Paragraph, picked.Offset);
            MoveTo(new Position(picked.Paragraph, picked.Offset + 1), true);
            e.Handled = true;
            return;
        }
        if (PositionAt(ToDocument(point.Position)) is not { } position) return;
        var now = DateTime.UtcNow;
        var near = Math.Abs(point.Position.X - lastClickPoint.X) < 4 && Math.Abs(point.Position.Y - lastClickPoint.Y) < 4;
        clicks = near && (now - lastClick).TotalMilliseconds < 500 ? clicks + 1 : 1;
        lastClick = now;
        lastClickPoint = point.Position;
        SettleComposition();
        var shift = IsDown(Windows.System.VirtualKey.Shift);
        if (clicks == 2)
        {
            var (from, to) = WordAround(position);
            anchor = new Position(position.Paragraph, from);
            MoveTo(new Position(position.Paragraph, to), true);
        }
        else if (clicks >= 3)
        {
            anchor = new Position(position.Paragraph, 0);
            MoveTo(new Position(position.Paragraph, position.Paragraph.Length), true);
        }
        else
        {
            MoveTo(position, shift);
            dragging = true;
            canvas.CapturePointer(e.Pointer);
        }
        e.Handled = true;
    }

    void OnPointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!dragging) return;
        var point = e.GetCurrentPoint(canvas);
        if (PositionAt(ToDocument(point.Position)) is { } position && position != focus) MoveTo(position, true);
    }

    void OnPointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!dragging) return;
        dragging = false;
        canvas.ReleasePointerCapture(e.Pointer);
    }

    void OnWheel(object sender, PointerRoutedEventArgs e)
    {
        var properties = e.GetCurrentPoint(canvas).Properties;
        var delta = properties.MouseWheelDelta;
        if (IsDown(Windows.System.VirtualKey.Control))
        {
            SetZoom(zoom * (delta > 0 ? 1.1f : 1 / 1.1f));
        }
        else if (properties.IsHorizontalMouseWheel || IsDown(Windows.System.VirtualKey.Shift))
        {
            scrollX += properties.IsHorizontalMouseWheel ? delta * 0.6 : -delta * 0.6;
            UpdateScrollBars();
        }
        else
        {
            scrollY -= delta * 0.8;
            UpdateScrollBars();
            PlaceInput();
        }
        e.Handled = true;
    }

    static bool IsDown(Windows.System.VirtualKey key) =>
        InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
}
