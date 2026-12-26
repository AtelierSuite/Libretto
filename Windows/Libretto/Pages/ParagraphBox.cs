using System.Numerics;
using System.Text;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Brushes;
using Microsoft.Graphics.Canvas.Effects;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;
using Windows.UI;
using Windows.UI.Text;

namespace Libretto.Pages;

sealed class InlineBox(float width, float height, float? baseline = null) : ICanvasTextInlineObject
{
    public float Baseline => baseline ?? height;
    public Size Size => new(width, height);
    public bool SupportsSideways => false;
    public Rect DrawBounds => new(0, 0, width, height);
    public CanvasLineBreakCondition BreakBefore => CanvasLineBreakCondition.Neutral;
    public CanvasLineBreakCondition BreakAfter => CanvasLineBreakCondition.Neutral;

    public void Draw(ICanvasTextRenderer textRenderer, Vector2 point, bool isSideways, bool isRightToLeft, object brush)
    {
    }
}

sealed class Span
{
    public int Start, Length;
    public Run Run = null!;
    public RunLook Look = null!;
    public float Shift, Size;
    public float? WidthFactor;
    public InlineBox? Box;
    public EquationBox? Equation;
    public CombinedText.Part[]? Combined;
    public float RotationScale;
    public (RunLook Look, float BaseX, float BaseY, float GuideX)? Ruby;
    /// How far inside its box a picture is drawn, when it is drawn past its frame.
    public float PastLeft, PastTop, PastRight, PastBottom;
}

/// Where text keeps clear of something set in the page: down from the top of a paragraph's text, across from its leading edge.
public readonly record struct Band(float Top, float Bottom, float Left, float Right);

/// Lines that share a width: the whole paragraph, or the part of it beside a picture.
sealed class Segment
{
    public CanvasTextLayout Layout = null!;
    public int Start, End, FirstLine, LineCount;
    public float X, Top, Width;
    public bool Whole;
}

/// A paragraph laid out to a width: its lines, and where its characters fall.
public sealed class ParagraphBox
{
    internal static void DrawDecoration(CanvasDrawingSession session, Decoration item, bool dark)
    {
        if (item.Border is { } edge) DrawBorder(session, item.Rect, item.Vertical, edge, dark);
        else DrawShading(session, item.Rect, item.Tone, item.Pattern, dark);
    }

    internal static (Rect First, Rect Second) DoubleBorder(Rect rect, bool vertical)
    {
        if (vertical) rect.Width /= 3;
        else rect.Height /= 3;
        var second = rect;
        if (vertical) second.X += 2 * rect.Width;
        else second.Y += 2 * rect.Height;
        return (rect, second);
    }

    internal static (Vector2 Start, Vector2 End) BorderAxis(Rect rect, bool vertical)
    {
        var x = (float)(rect.X + (vertical ? rect.Width / 2 : 0));
        var y = (float)(rect.Y + (vertical ? 0 : rect.Height / 2));
        return (new(x, y), new(vertical ? x : (float)rect.Right, vertical ? (float)rect.Bottom : y));
    }

    static void DrawBorder(CanvasDrawingSession session, Rect rect, bool vertical, BorderLine edge, bool dark)
    {
        var color = edge.Color.For(dark);
        var thickness = (float)(vertical ? rect.Width : rect.Height);
        if (thickness <= 0) return;
        if (edge.Style == "double")
        {
            var (first, second) = DoubleBorder(rect, vertical);
            session.FillRectangle(first, color);
            session.FillRectangle(second, color);
        }
        else if (edge.Dashes is { } pattern)
        {
            using var stroke = new CanvasStrokeStyle { CustomDashStyle = pattern };
            var (start, end) = BorderAxis(rect, vertical);
            session.DrawLine(start, end, color, thickness, stroke);
        }
        else session.FillRectangle(rect, color);
    }

    static void DrawShading(CanvasDrawingSession session, Rect rect, Tone background, Shading? pattern, bool dark)
    {
        if (pattern == null)
        {
            session.FillRectangle(rect, background.For(dark));
            return;
        }
        var cells = pattern.Cells.Select(bit => (bit == '1' ? pattern.Foreground : pattern.Background).For(dark)).ToArray();
        using var tile = CanvasBitmap.CreateFromColors(session, cells, 8, 8);
        using var brush = new CanvasImageBrush(session, tile)
        {
            ExtendX = CanvasEdgeBehavior.Wrap, ExtendY = CanvasEdgeBehavior.Wrap,
            Interpolation = CanvasImageInterpolation.NearestNeighbor,
            Transform = Matrix3x2.CreateTranslation((float)rect.X, (float)rect.Y),
        };
        session.FillRectangle(rect, brush);
    }

    public const float PX = 96f / 72f;
    const float Narrowest = 72 * PX;

    public Paragraph Paragraph;
    public string? WritingDirection;
    public readonly float Width;
    public float TextX, TextWidth, Before, After, TextHeight;
    public float[] LineTop = [], LineHeight = [], LineBaseline = [];
    public int[] LineStart = [];
    public int Prefix;
    internal List<Span> Spans = new();
    internal List<Segment> Segments = new();
    readonly DocModel doc;
    internal RunLook LookAt(int style) => doc.Looks[style];
    readonly ICanvasResourceCreator device;
    Band[] bands = [];
    RunLook first = null!;
    CanvasTextLayout? label;
    RunLook? labelLook;
    float labelX, labelShift, borderInset, emphasisAbove, emphasisBelow;
    string text = "";

    public float Height => Before + TextHeight + After;
    public int LineCount => LineTop.Length;
    public int TextLength => text.Length - Prefix;

    public ParagraphBox(Paragraph paragraph, DocModel doc, float width, ICanvasResourceCreator device)
    {
        Paragraph = paragraph;
        Width = width;
        this.doc = doc;
        this.device = device;
        Build();
        Lay();
    }

    (float, float, float) MeasureMath(string value, float size, bool italic)
    {
        using var format = TextPainter.MathFormat(size, italic);
        using var layout = new CanvasTextLayout(device, value, format, 0, 0);
        var line = layout.LineMetrics[0];
        return ((float)layout.LayoutBoundsIncludingTrailingWhitespace.Width, line.Baseline, line.Height - line.Baseline);
    }

    void Build()
    {
        var look = Paragraph.Look;
        var builder = new StringBuilder();
        var hanging = look.First < 0 && Paragraph.Label != null;
        TextX = (float)Math.Max(0, look.Left) * PX;
        if (look.First > 0 && (Paragraph.Label == null || look.Suffix == null))
        {
            builder.Append('\uFFFC');
            Prefix = 1;
        }
        else if (look.First < 0 && !hanging)
        {
            // No hanging indent without a label to hang: every line starts where the first would.
            TextX = (float)Math.Max(0, look.Left + look.First) * PX;
        }
        TextWidth = Math.Max(24, Width - TextX - (float)Math.Max(0, look.Right) * PX);
        var tallest = float.MaxValue;
        if (doc.Sections.Count > 0)
        {
            var setup = doc.Sections[0];
            tallest = (float)(setup.Height - setup.Top - setup.Bottom) * PX * 0.75f;
        }

        foreach (var run in Paragraph.Runs)
        {
            var runLook = doc.Looks[Math.Clamp(run.Style, 0, doc.Looks.Count - 1)];
            if (runLook.Border is { } edge)
                borderInset = Math.Max(borderInset, (edge.Space + edge.Width * (edge.Style == "double" ? 3 : 1) + 0.5f) * PX);
            var span = new Span { Start = builder.Length, Run = run, Look = runLook };
            switch (run.Kind)
            {
                case RunKind.Text:
                case RunKind.Token:
                    if (runLook.Caps || runLook.SmallCaps) foreach (var character in run.Text) builder.Append(char.ToUpperInvariant(character));
                    else builder.Append(run.Text);
                    break;
                case RunKind.Tab: builder.Append('\t'); break;
                case RunKind.Column when span.Start > Prefix && run != Paragraph.Runs[^1]:
                case RunKind.Break: builder.Append('\u2028'); break;
                // A floating picture takes no room in its line: the page sets it where it sits.
                case RunKind.Image: builder.Append(run.Picture is { Floats: true } ? '\u200B' : '\uFFFC'); break;
                default: builder.Append('\u200B'); break;
            }
            span.Length = builder.Length - span.Start;
            span.Size = (float)runLook.Size * PX;
            if (runLook.Vertical != null)
            {
                span.Shift = runLook.Vertical == "super" ? -span.Size * 0.33f : span.Size * 0.12f;
                span.Size *= 0.65f;
            }
            span.Shift -= (float)runLook.Position * PX;
            if (runLook.Emphasis == "underDot") emphasisBelow = Math.Max(emphasisBelow, span.Size * 0.34f);
            else if (runLook.Emphasis != null) emphasisAbove = Math.Max(emphasisAbove, span.Size * 0.34f);
            if (run.Kind == RunKind.Token && run.Combined is { } combined && run.Text == run.TokenText && span.Length > 0)
            {
                var block = combined.Layout(run.Style, (piece, scale) =>
                {
                    var part = doc.Looks[piece.Style];
                    using var format = TextPainter.AnnotationFormat(part, (float)part.Size * PX * scale);
                    using var layout = new CanvasTextLayout(device, piece.Text, format, 0, 0);
                    var line = layout.LineMetrics[0];
                    return ((float)layout.LayoutBoundsIncludingTrailingWhitespace.Width, line.Height, line.Baseline);
                });
                span.RotationScale = block.RotationScale;
                span.Combined = block.Parts;
                span.Box = new InlineBox(block.Width, block.Height, block.Baseline);
            }
            if (run.Kind == RunKind.Token && run.Guide is { } guide && run.Text == run.TokenText && span.Length > 0)
            {
                var reading = doc.Looks[Math.Clamp(guide.Style, 0, doc.Looks.Count - 1)];
                using var baseFormat = TextPainter.AnnotationFormat(runLook, span.Size);
                using var guideFormat = TextPainter.AnnotationFormat(reading, (float)reading.Size * PX);
                using var body = new CanvasTextLayout(device, run.Text, baseFormat, 0, 0);
                using var annotation = new CanvasTextLayout(device, guide.Text, guideFormat, 0, 0);
                var line = body.LineMetrics[0];
                var top = annotation.LineMetrics[0];
                var position = guide.Position((float)body.LayoutBounds.Width, line.Baseline,
                    (float)annotation.LayoutBounds.Width, top.Baseline, top.Height, PX);
                span.Ruby = (reading, position.BaseX, position.BaseY, position.GuideX);
                span.Box = new InlineBox(position.Width, position.BaseY + line.Height, position.BaseY + line.Baseline);
            }
            if (run.Kind == RunKind.Token && run.Equation is { } math && run.Text == run.TokenText && span.Length > 0)
            {
                var equation = EquationBox.Layout(math, span.Size, TextWidth, tallest, MeasureMath);
                if (equation.Width > 0 && equation.Height > 0)
                {
                    span.Equation = equation;
                    span.Box = new InlineBox(equation.Width, equation.Height, equation.Above);
                }
            }
            if (run.Kind == RunKind.Image && run.Picture is { Floats: false } picture)
            {
                // Never wider than the text, nor taller than most of a page; what a shape draws past its frame takes room too.
                var past = ShapePainter.Past(picture, true);
                var width = (float)(picture.Width + past.Left + past.Right) * PX;
                var height = (float)(picture.Height + past.Top + past.Bottom) * PX;
                var scale = Math.Min(1, Math.Min(TextWidth / Math.Max(width, 1), tallest / Math.Max(height, 1)));
                span.Box = new InlineBox(width * scale, height * scale);
                span.PastLeft = past.Left * PX * scale;
                span.PastTop = past.Top * PX * scale;
                span.PastRight = past.Right * PX * scale;
                span.PastBottom = past.Bottom * PX * scale;
            }
            Spans.Add(span);
        }
        text = builder.ToString();
        first = Paragraph.Runs.Count > 0 ? doc.Looks[Math.Clamp(Paragraph.Runs[0].Style, 0, doc.Looks.Count - 1)]
            : doc.Looks[Math.Clamp(Paragraph.Label != null ? Paragraph.LabelStyle : doc.DefaultRun, 0, doc.Looks.Count - 1)];
        Before = (float)look.Before * PX;
        After = (float)look.After * PX;

        if (Paragraph.Label is { Length: > 0 } labelText)
        {
            labelLook = doc.Looks[Math.Clamp(Paragraph.LabelStyle, 0, doc.Looks.Count - 1)];
            using var labelFormat = new CanvasTextFormat
            {
                FontFamily = labelLook.Family ?? DefaultFamily(doc), FontSize = (float)labelLook.Size * PX,
                WordWrapping = CanvasWordWrapping.NoWrap,
                FontWeight = new FontWeight { Weight = (ushort)(labelLook.Bold ? 700 : 400) },
                FontStyle = labelLook.Italic ? FontStyle.Italic : FontStyle.Normal,
            };
            label = new CanvasTextLayout(device, labelText.Trim(), labelFormat, 0, 0);
            ApplyFeatures(label, 0, labelText.Trim().Length, labelLook);
            if (look.Suffix != null)
            {
                using var space = new CanvasTextLayout(device, " ", labelFormat, 0, 0);
                var placement = look.LabelPlacement(Paragraph.Bullet?.Width ?? label.LayoutBounds.Width / PX,
                    space.LayoutBoundsIncludingTrailingWhitespace.Width / PX, Width / PX);
                labelX = (float)placement.LabelX * PX;
                labelShift = (float)placement.FirstLineShift * PX;
                return;
            }
            var room = hanging ? (float)-look.First * PX : 18 * PX;
            labelX = TextX - room;
            if (labelX < 0) labelX = Math.Max(0, TextX - (float)label.LayoutBounds.Width - 6);
        }
    }

    static void ApplyFeatures(CanvasTextLayout layout, int start, int length, RunLook look)
    {
        if (look.Kerning is bool kern) layout.SetPairKerning(start, length, kern);
        if (look.Features.Length == 0) return;
        var typography = new CanvasTypography();
        foreach (var (tag, enabled) in look.Features)
        {
            var name = tag[0] | (tag[1] << 8) | (tag[2] << 16) | (tag[3] << 24);
            typography.AddFeature((CanvasTypographyFeatureName)name, enabled ? 1u : 0u);
        }
        layout.SetTypography(start, length, typography);
    }

    /// The text from a character on, laid out to a width.
    CanvasTextLayout Make(int from, float width)
    {
        var look = Paragraph.Look;
        using var format = new CanvasTextFormat
        {
            FontFamily = first.Family ?? DefaultFamily(doc),
            FontSize = (float)first.Size * PX,
            WordWrapping = CanvasWordWrapping.Wrap,
            IncrementalTabStop = doc.IsCode ? (float)first.Size * PX * 0.6f * 4 : 36 * PX,
            Direction = look.RightToLeft ? CanvasTextDirection.RightToLeftThenTopToBottom : CanvasTextDirection.LeftToRightThenTopToBottom,
            HorizontalAlignment = look.Align switch
            {
                "center" => CanvasHorizontalAlignment.Center,
                "right" => CanvasHorizontalAlignment.Right,
                "justify" => CanvasHorizontalAlignment.Justified,
                _ => CanvasHorizontalAlignment.Left,
            },
        };
        if ((borderInset > 0 || emphasisAbove + emphasisBelow > 0) && look.LineExact == null)
        {
            var natural = Math.Max(1, format.FontSize * 1.2f);
            var above = (borderInset + emphasisAbove) / natural;
            var below = (borderInset + emphasisBelow) / natural;
            var spacing = Math.Max(1, (float)(look.LineMultiple ?? 1));
            format.LineSpacingMode = CanvasLineSpacingMode.Proportional;
            format.LineSpacing = spacing + above + below;
            format.LineSpacingBaseline = spacing + above;
        }
        else if (look.LineExact is { } exact)
        {
            format.LineSpacingMode = CanvasLineSpacingMode.Uniform;
            format.LineSpacing = (float)exact * PX;
            format.LineSpacingBaseline = (float)exact * PX * 0.8f;
        }
        else if (look.LineMultiple is { } multiple && Math.Abs(multiple - 1) > 0.01)
        {
            format.LineSpacingMode = CanvasLineSpacingMode.Proportional;
            format.LineSpacing = (float)multiple;
            format.LineSpacingBaseline = (float)multiple;
        }
        var layout = new CanvasTextLayout(device, from == 0 ? text : text[from..], format, width, 0);
        if (Prefix == 1 && from == 0) layout.SetInlineObject(0, 1, new InlineBox((float)look.First * PX, 0));
        for (var index = 0; index < Spans.Count; index++)
        {
            var span = Spans[index];
            var start = Math.Max(span.Start, from) - from;
            var length = span.Start + span.Length - Math.Max(span.Start, from);
            if (length <= 0) continue;
            var runLook = span.Look;
            layout.SetFontFamily(start, length, runLook.Family ?? DefaultFamily(doc));
            layout.SetFontSize(start, length, span.Size);
            if (runLook is { SmallCaps: true, Caps: false } && span.Run.Kind is RunKind.Text or RunKind.Token)
                for (var at = start; at < start + length; at++)
                    if (char.IsLower(span.Run.Text[at + from - span.Start])) layout.SetFontSize(at, 1, span.Size * 0.8f);
            ApplyFeatures(layout, start, length, runLook);
            if (runLook.Bold) layout.SetFontWeight(start, length, new FontWeight { Weight = 700 });
            if (runLook.Italic) layout.SetFontStyle(start, length, FontStyle.Italic);
            if (runLook.Underline != null || span.Run.Revision == "ins" || span.Run.Composing) layout.SetUnderline(start, length, true);
            if (runLook.Strike > 0 || span.Run.Revision == "del") layout.SetStrikethrough(start, length, true);
            if (runLook.Spacing != 0) layout.SetCharacterSpacing(start, length, 0, (float)runLook.Spacing * PX, 0);
            if (span.Box != null) layout.SetInlineObject(start, length, span.Box);
            layout.SetCustomBrush(start, length, index);
        }
        var spanIndex = 0;
        foreach (var gap in look.ScriptGaps(text, from))
        {
            while (spanIndex + 1 < Spans.Count && Spans[spanIndex + 1].Start <= gap.Start) spanIndex++;
            var span = Spans[spanIndex];
            var east = spanIndex + 1 < Spans.Count && Spans[spanIndex + 1].Start <= gap.East ? Spans[spanIndex + 1] : span;
            layout.SetCharacterSpacing(gap.Start - from, gap.Length, 0, (float)span.Look.Spacing * PX + east.Size / 8, 0);
        }
        if (Spans.Any(s => s.Look.ScaleX != 1 || s.Look.FitWidth > 0)) ScaleRuns(layout, from);
        if (doc.IsMargin && from == 0 && look.Tabs.Count > 0 && !look.RightToLeft)
        {
            var tabs = Spans.Where(s => s.Run.Kind == RunKind.Tab).ToList();
            foreach (var tab in tabs) layout.SetInlineObject(tab.Start, 1, new InlineBox(0, 0));
            for (int i = 0; i < tabs.Count && i < look.Tabs.Count; i++)
            {
                var (position, alignment) = look.Tabs[i];
                var start = tabs[i].Start;
                var end = i + 1 < tabs.Count ? tabs[i + 1].Start : text.Length;
                var x = layout.GetCaretPosition(start, false).X;
                var extent = Math.Max(0, layout.GetCaretPosition(end - 1, true).X - x);
                var offset = alignment == "right" ? extent : alignment == "center" ? extent / 2 : 0;
                var space = Math.Max(0, (position - (float)look.Left) * PX - offset - x - 0.01f);
                layout.SetInlineObject(start, 1, new InlineBox(space, 0));
            }
        }
        if (look.LineAtLeast is { } least && layout.LineMetrics is { Length: > 0 } lines && lines.Max(line => line.Height) < least * PX)
        {
            layout.LineSpacingMode = CanvasLineSpacingMode.Uniform;
            layout.LineSpacing = (float)least * PX;
            layout.LineSpacingBaseline = (float)least * PX - lines.Max(line => line.Height - line.Baseline);
        }
        return layout;
    }

    void ScaleRuns(CanvasTextLayout layout, int from)
    {
        var clusters = layout.ClusterMetrics;
        int index = 0, position = from;
        for (int i = 0; i < Spans.Count; i++)
        {
            var span = Spans[i];
            if (span.Start + span.Length <= from || span.Run.Kind is not (RunKind.Text or RunKind.Token)) continue;
            var look = span.Look;
            if (look.ScaleX == 1 && look.FitWidth <= 0) continue;
            var first = i;
            if (look.FitWidth > 0 && look.FitId != null)
                while (i + 1 < Spans.Count && Spans[i + 1].Look.FitId == look.FitId && Spans[i + 1].Look.FitWidth == look.FitWidth
                       && Spans[i + 1].Run.Kind is RunKind.Text or RunKind.Token) i++;
            while (index < clusters.Length && position < span.Start) position += clusters[index++].CharacterCount;
            var start = index;
            var offset = position;
            float natural = 0;
            while (index < clusters.Length && position < Spans[i].Start + Spans[i].Length)
            {
                natural += clusters[index].Width;
                position += clusters[index++].CharacterCount;
            }
            if (natural <= 0) continue;
            var scale = span.WidthFactor ?? (look.FitWidth > 0 ? Math.Clamp(look.FitWidth * PX / natural, 0.01f, 100f) : look.ScaleX);
            for (int j = first; j <= i; j++) Spans[j].WidthFactor = scale;
            for (int k = start; k < index; k++)
            {
                while (first < i && offset >= Spans[first + 1].Start) first++;
                var cluster = clusters[k];
                var spacing = (float)Spans[first].Look.Spacing * PX + cluster.Width * (scale - 1);
                layout.SetCharacterSpacing(offset - from, cluster.CharacterCount, 0, spacing, 0);
                offset += cluster.CharacterCount;
            }
        }
    }

    /// Lays the lines out again clear of `next`; false if they are as they were.
    public bool Wrap(Band[] next)
    {
        if (bands.AsSpan().SequenceEqual(next)) return false;
        bands = next;
        Lay();
        return true;
    }

    /// The room across a line at `y`, `height` tall, clear of the bands: each stretch wide enough for words, leading edge first.
    (float Left, float Width)[] Rooms(float y, float height)
    {
        if (bands.Length == 0) return [(0, TextWidth)];
        var open = new List<(float From, float To)> { (0, TextWidth) };
        foreach (var band in bands)
        {
            if (y >= band.Bottom - 0.01f || y + height <= band.Top + 0.01f) continue;
            float from = band.Left - TextX, to = band.Right - TextX;
            for (var index = open.Count - 1; index >= 0; index--)
            {
                var (left, right) = open[index];
                if (to <= left || from >= right) continue;
                open.RemoveAt(index);
                if (from > left) open.Add((left, from));
                if (to < right) open.Add((to, right));
            }
        }
        var least = Math.Min(Narrowest, TextWidth);
        return open.Where(room => room.To - room.From >= least).OrderBy(room => room.From).Select(room => (room.From, room.To - room.From)).ToArray();
    }

    float Below(float y, float height)
    {
        var next = float.MaxValue;
        foreach (var band in bands)
        {
            if (y >= band.Bottom - 0.01f || y + height <= band.Top + 0.01f) continue;
            next = Math.Min(next, band.Bottom);
        }
        return next > y && next < float.MaxValue ? next : y + height;
    }

    void Lay()
    {
        foreach (var segment in Segments) segment.Layout.Dispose();
        Segments.Clear();
        var tops = new List<float>();
        var heights = new List<float>();
        var baselines = new List<float>();
        var starts = new List<int>();
        float y = 0;
        var start = 0;
        var estimate = (float)first.Size * PX * 1.2f;
        var tries = 0;
        while (true)
        {
            var rooms = Rooms(y, estimate);
            if (rooms.Length == 0 && tries++ < 400)
            {
                y = Below(y, estimate);
                continue;
            }
            if (rooms.Length == 0) rooms = [(0, TextWidth)];
            if (rooms.Length > 1)
            {
                // Words on both sides of a picture: one line in each stretch, read across.
                var (lines, segments, from) = (tops.Count, Segments.Count, start);
                var tallest = 0f;
                var done = false;
                foreach (var room in rooms)
                {
                    var part = Make(start, room.Width);
                    var partMetrics = part.LineMetrics;
                    var metric = partMetrics[0];
                    tops.Add(y);
                    heights.Add(metric.Height);
                    baselines.Add(metric.Baseline);
                    starts.Add(start);
                    Segments.Add(new Segment
                    {
                        Layout = part, Start = start, End = start + metric.CharacterCount, FirstLine = tops.Count - 1, LineCount = 1,
                        X = room.Left, Top = y, Width = room.Width, Whole = partMetrics.Length == 1,
                    });
                    start += metric.CharacterCount;
                    tallest = Math.Max(tallest, metric.Height);
                    if (partMetrics.Length > 1) continue;
                    Segments[^1].End = text.Length;
                    done = true;
                    break;
                }
                if (tallest > estimate + 0.5f && tries++ < 400 && !Rooms(y, tallest).AsSpan().SequenceEqual(rooms))
                {
                    // Taller than was guessed, and so beside something else.
                    for (var index = Segments.Count - 1; index >= segments; index--) Segments[index].Layout.Dispose();
                    Segments.RemoveRange(segments, Segments.Count - segments);
                    foreach (var list in new[] { tops, heights, baselines }) list.RemoveRange(lines, list.Count - lines);
                    starts.RemoveRange(lines, starts.Count - lines);
                    start = from;
                    estimate = tallest;
                    continue;
                }
                y += tallest;
                estimate = tallest;
                if (done) break;
                continue;
            }
            var free = rooms[0];
            var shift = start == 0 && bands.Length == 0 ? labelShift : 0;
            var leftShift = Paragraph.Look.RightToLeft ? 0 : shift;
            var lineWidth = Math.Max(24, free.Width - shift);
            var layout = Make(start, lineWidth);
            var metrics = layout.LineMetrics;
            var take = 0;
            var used = 0f;
            var characters = 0;
            foreach (var metric in metrics)
            {
                if (shift != 0 && take > 0) break;
                if (bands.Length > 0 && (Rooms(y + used, metric.Height) is not { Length: 1 } beside || beside[0] != free)) break;
                tops.Add(y + used);
                heights.Add(metric.Height);
                baselines.Add(metric.Baseline);
                starts.Add(start + characters);
                take++;
                used += metric.Height;
                characters += metric.CharacterCount;
            }
            if (take == 0)
            {
                // The line is taller than was guessed and meets something the guess cleared.
                layout.Dispose();
                if (tries++ > 400) bands = [];
                estimate = metrics.Length > 0 ? metrics[0].Height : estimate;
                continue;
            }
            Segments.Add(new Segment
            {
                Layout = layout, Start = start, End = start + characters, FirstLine = tops.Count - take, LineCount = take,
                X = free.Left + leftShift, Top = y, Width = lineWidth, Whole = take == metrics.Length,
            });
            y += used;
            start += characters;
            estimate = heights[^1];
            if (take == metrics.Length)
            {
                Segments[^1].End = text.Length;
                break;
            }
        }
        LineTop = tops.ToArray();
        LineHeight = heights.ToArray();
        LineBaseline = baselines.ToArray();
        LineStart = starts.ToArray();
        TextHeight = y;
    }

    static string DefaultFamily(DocModel doc) => doc.IsCode ? "Cascadia Mono" : "Segoe UI";

    public int LineOf(int offset)
    {
        var index = offset + Prefix;
        for (var line = LineStart.Length - 1; line >= 0; line--) if (index >= LineStart[line]) return line;
        return 0;
    }

    Segment SegmentOf(int line)
    {
        foreach (var segment in Segments) if (line < segment.FirstLine + segment.LineCount) return segment;
        return Segments[^1];
    }

    /// Where the caret stands before the unit at `offset`, from the top left of the text.
    public (float X, float Top, float Height) Caret(int offset)
    {
        var index = Math.Clamp(offset + Prefix, Prefix, text.Length);
        var line = LineOf(index - Prefix);
        var segment = SegmentOf(line);
        var local = index - segment.Start;
        var length = text.Length - segment.Start;
        Vector2 point;
        if (length == 0) point = segment.Layout.GetCaretPosition(0, false);
        else if (local >= length) point = segment.Layout.GetCaretPosition(length - 1, true);
        else point = segment.Layout.GetCaretPosition(Math.Max(0, local), false);
        if (index >= text.Length && text.Length > 0 && text[^1] == '\u2028')
        {
            line = LineCount - 1;
            segment = SegmentOf(line);
            point = new Vector2(Paragraph.Look.Align switch { "center" => segment.Width / 2, "right" => segment.Width, _ => 0 }, 0);
        }
        return (segment.X + point.X, LineTop[line], LineHeight[line]);
    }

    /// The offset nearest a point, from the top left of the text.
    public int Hit(float x, float y)
    {
        if (text.Length == Prefix) return 0;
        var line = 0;
        for (var index = LineCount - 1; index >= 0; index--)
        {
            if (y >= LineTop[index])
            {
                line = index;
                break;
            }
        }
        // Lines side by side past a picture: the one the point is in, or the nearest before it.
        while (line > 0 && LineTop[line - 1] == LineTop[line] && x < SegmentOf(line).X) line--;
        var segment = SegmentOf(line);
        var last = segment.FirstLine + segment.LineCount - 1;
        var local = Math.Clamp(y - segment.Top, LineTop[line] - segment.Top, Math.Max(0, LineTop[last] + LineHeight[last] - segment.Top - 1));
        segment.Layout.HitTest(x - segment.X, local, out var region, out var trailing);
        var found = region.CharacterIndex + segment.Start;
        if (trailing && found < text.Length && text[found] != '\u2028') found += Math.Max(1, region.CharacterCount);
        found = Math.Clamp(found, segment.Start, segment.End);
        return Math.Clamp(found - Prefix, 0, TextLength);
    }

    /// Where characters fall, from the top left of the text; `from` counts every character laid out.
    IEnumerable<Rect> Laid(int from, int length)
    {
        foreach (var segment in Segments)
        {
            var start = Math.Max(from, segment.Start);
            var end = Math.Min(from + length, segment.End);
            if (end <= start) continue;
            foreach (var region in segment.Layout.GetCharacterRegions(start - segment.Start, end - start))
            {
                var bounds = region.LayoutBounds;
                yield return new Rect(bounds.X + segment.X, bounds.Y + segment.Top, bounds.Width, bounds.Height);
            }
        }
    }

    internal static IEnumerable<Rect> BorderRegions(IEnumerable<Rect> regions)
    {
        Rect? previous = null;
        foreach (var next in regions)
        {
            if (previous is { } rect)
            {
                if (Math.Abs(rect.Y - next.Y) < 0.5 && rect.Right >= next.Left - 0.5 && next.Right >= rect.Left - 0.5)
                {
                    var left = Math.Min(rect.Left, next.Left);
                    previous = new Rect(left, rect.Y, Math.Max(rect.Right, next.Right) - left, Math.Max(rect.Height, next.Height));
                    continue;
                }
                yield return rect;
            }
            previous = next;
        }
        if (previous is { } last) yield return last;
    }

    public IEnumerable<Rect> Regions(int from, int to) => to <= from ? [] : Laid(from + Prefix, to - from);

    /// Draws the lines from `firstLine`, the first at `top`; `x` is the paragraph's leading edge.
    internal void Draw(CanvasDrawingSession session, TextPainter painter, float x, float top, int firstLine, int lineCount, (int From, int To)? selection)
    {
        var originY = top - LineTop[firstLine];
        var bottomLine = Math.Min(LineCount, firstLine + lineCount) - 1;
        var height = LineTop[bottomLine] + LineHeight[bottomLine] - LineTop[firstLine];
        var dark = painter.Dark;
        var edgeLeft = x + (float)Math.Max(0, Paragraph.Look.Left) * PX;
        var edgeWidth = Math.Max(24, Width - (float)(Math.Max(0, Paragraph.Look.Left) + Math.Max(0, Paragraph.Look.Right)) * PX);
        if (Paragraph.Look.Background is { } background)
        {
            float Reach(char side) => Paragraph.Look.Borders is { } all && all.TryGetValue(side, out var edge) ? (float)edge.Space * PX : 0;
            DrawShading(session, new Rect(edgeLeft - Reach('l'), top, edgeWidth + Reach('l') + Reach('r'), height),
                background, Paragraph.Look.Pattern, dark);
        }
        if (Paragraph.Look.Borders is { } borders)
        {
            foreach (var (side, edge) in borders)
            {
                var width = Math.Max(0.75f, (float)edge.Width * PX);
                var space = (float)edge.Space * PX;
                Rect? rect = side switch
                {
                    't' when firstLine == 0 => new Rect(edgeLeft, top - space - width, edgeWidth, width),
                    'b' when bottomLine == LineCount - 1 => new Rect(edgeLeft, top + height + space, edgeWidth, width),
                    'l' => new Rect(edgeLeft - space - width, top, width, height),
                    'r' => new Rect(edgeLeft + edgeWidth + space, top, width, height),
                    _ => null,
                };
                if (rect.HasValue) DrawBorder(session, rect.Value, side is 'l' or 'r', edge, dark);
            }
        }
        float lineTop = originY + LineTop[firstLine], lineBottom = lineTop + height;
        bool Shown(Rect bounds) => originY + bounds.Y + bounds.Height / 2 >= lineTop && originY + bounds.Y + bounds.Height / 2 <= lineBottom;
        foreach (var span in Spans)
        {
            var fill = span.Look.Highlight ?? span.Look.Shade;
            if (fill == null || span.Length == 0) continue;
            foreach (var bounds in Laid(span.Start, span.Length))
            {
                if (Shown(bounds)) session.FillRectangle(x + TextX + (float)bounds.X, originY + (float)bounds.Y, (float)bounds.Width, (float)bounds.Height, fill.Value.For(dark));
            }
        }
        for (var i = 0; i < Spans.Count; i++)
        {
            if (Spans[i].Look.Border is not { } edge) continue;
            var from = Spans[i].Start;
            while (i + 1 < Spans.Count && Spans[i + 1].Look.Border == edge) i++;
            var width = edge.Width * PX * (edge.Style == "double" ? 3 : 1);
            var pad = edge.Space * PX + width;
            foreach (var bounds in BorderRegions(Laid(from, Spans[i].Start + Spans[i].Length - from)))
            {
                if (!Shown(bounds) || bounds.Width <= 0) continue;
                var left = x + TextX + bounds.X - pad;
                var inset = Paragraph.Look.LineExact == null ? Math.Min(borderInset, bounds.Height / 3) : 0;
                var y = originY + bounds.Y + inset - pad;
                var w = bounds.Width + 2 * pad;
                var h = bounds.Height + 2 * (pad - inset);
                DrawBorder(session, new Rect(left, y, w, width), false, edge, dark);
                DrawBorder(session, new Rect(left, y + h - width, w, width), false, edge, dark);
                DrawBorder(session, new Rect(left, y, width, h), true, edge, dark);
                DrawBorder(session, new Rect(left + w - width, y, width, h), true, edge, dark);
            }
        }
        if (selection is { } range)
        {
            foreach (var bounds in Regions(range.From, range.To))
            {
                if (Shown(bounds)) session.FillRectangle(x + TextX + (float)bounds.X, originY + (float)bounds.Y, Math.Max(3, (float)bounds.Width), (float)bounds.Height, painter.SelectionColor);
            }
            if (range.To > TextLength && bottomLine == LineCount - 1)
            {
                // The paragraph mark, selected with what follows.
                var end = Caret(TextLength);
                session.FillRectangle(x + TextX + end.X, originY + end.Top, 6, end.Height, painter.SelectionColor);
            }
        }
        painter.Begin(session, this);
        foreach (var segment in Segments)
        {
            var from = Math.Max(firstLine, segment.FirstLine);
            var to = Math.Min(bottomLine, segment.FirstLine + segment.LineCount - 1);
            if (to < from) continue;
            var lastOfLayout = segment.Whole && to == segment.FirstLine + segment.LineCount - 1;
            var firstOfLayout = from == segment.FirstLine;
            // Only the lines asked for: the layout may hold more, for the next page or the part past a picture.
            using var layer = firstOfLayout && lastOfLayout ? null : session.CreateLayer(1, new Rect(
                x - 40, originY + LineTop[from] - (firstOfLayout ? 12 : 0), Width + 80,
                LineTop[to] + LineHeight[to] - LineTop[from] + (firstOfLayout ? 12 : 0) + (lastOfLayout ? 12 : 0)));
            segment.Layout.DrawToTextRenderer(painter, x + TextX + segment.X, originY + segment.Top);
        }
        if (Paragraph.MarkRevision != null && bottomLine == LineCount - 1)
        {
            // The paragraph's mark, a change like any other.
            var end = Caret(TextLength);
            using var format = new CanvasTextFormat { FontFamily = "Segoe UI", FontSize = Math.Max(8, end.Height * 0.6f), WordWrapping = CanvasWordWrapping.NoWrap };
            using var mark = new CanvasTextLayout(session, "\u00B6", format, 0, 0);
            var bounds = mark.LayoutBounds;
            var markX = x + TextX + end.X + 2;
            var markY = originY + end.Top + (end.Height - (float)bounds.Height) / 2;
            session.DrawTextLayout(mark, markX, markY, painter.RevisionColor);
            session.FillRectangle(markX, markY + (float)bounds.Height * (Paragraph.MarkRevision == "del" ? 0.55f : 0.95f), (float)bounds.Width, 1, painter.RevisionColor);
        }
        if (label != null && firstLine == 0 && labelLook != null)
        {
            var left = x + labelX + (bands.Length > 0 ? Segments[0].X : 0);
            var bottom = originY + LineTop[0] + LineBaseline[0];
            if (Paragraph.Bullet is { } bullet && painter.PictureSource(bullet) is { } bitmap)
            {
                var bulletTop = bottom - (labelLook.Size * 0.5 + bullet.Height) * PX / 2;
                session.DrawImage(bitmap, new Rect(left, bulletTop, bullet.Width * PX, bullet.Height * PX), bitmap.Bounds);
                return;
            }
            var color = labelLook.Color?.For(dark) ?? painter.TextColor;
            var baseline = label.LineMetrics.Length > 0 ? label.LineMetrics[0].Baseline : 0;
            session.DrawTextLayout(label, left, bottom - baseline, color);
        }
    }
}

/// Draws a paragraph's glyphs in their runs' colours, with what DirectWrite has no word for: raised and lowered text, pictures.
sealed class TextPainter : ICanvasTextRenderer
{
    public bool Dark;
    public Color TextColor, SelectionColor, RevisionColor;
    public Func<Picture, CanvasBitmap?> PictureSource = _ => null;
    CanvasDrawingSession session = null!;
    ParagraphBox box = null!;
    readonly Dictionary<Color, CanvasSolidColorBrush> brushes = new();

    public float Dpi => session.Dpi;
    public bool PixelSnappingDisabled => true;
    public Matrix3x2 Transform => session.Transform;

    public void Begin(CanvasDrawingSession session, ParagraphBox box)
    {
        if (!ReferenceEquals(this.session, session))
        {
            foreach (var brush in brushes.Values) brush.Dispose();
            brushes.Clear();
        }
        this.session = session;
        this.box = box;
    }

    CanvasSolidColorBrush Brush(Color color)
    {
        if (!brushes.TryGetValue(color, out var brush)) brushes[color] = brush = new CanvasSolidColorBrush(session, color);
        return brush;
    }

    Span? SpanOf(object brush) => brush is int index && index >= 0 && index < box.Spans.Count ? box.Spans[index] : null;

    Color ColorOf(Span? span)
    {
        if (span == null) return TextColor;
        if (span.Run.Revision != null) return RevisionColor;
        if (box.Paragraph.Tints != null) return TextColor;
        var ink = span.Look.Color?.For(Dark) ?? TextColor;
        ink.A = (byte)Math.Round(ink.A * span.Look.InkAlpha);
        return ink;
    }

    public void DrawGlyphRun(
        Vector2 point, CanvasFontFace fontFace, float fontSize, CanvasGlyph[] glyphs, bool isSideways, uint bidiLevel, object brush,
        CanvasTextMeasuringMode measuringMode, string localeName, string textString, int[] clusterMapIndices, uint characterIndex,
        CanvasGlyphOrientation glyphOrientation)
    {
        if (glyphs == null || glyphs.Length == 0) return;
        var span = SpanOf(brush);
        if (span?.Run.Kind is RunKind.Page or RunKind.Column) return;
        if (span != null) point.Y += span.Shift;
        var color = ColorOf(span);
        if (span?.Look.Emphasis is { } mark && !isSideways)
        {
            var y = point.Y + fontSize * (mark == "underDot" ? 0.34f : -1.08f);
            foreach (var offset in MarkCenters(textString, clusterMapIndices, glyphs))
            {
                var center = new Vector2(point.X + (bidiLevel % 2 == 0 ? offset : -offset), y);
                if (mark == "circle") session.DrawCircle(center, fontSize * 0.125f, color, fontSize * 0.045f);
                else if (mark == "comma")
                {
                    var delta = new Vector2(fontSize * 0.06f, -fontSize * 0.1f);
                    session.DrawLine(center - delta, center + delta, color, fontSize * 0.11f);
                    session.FillCircle(center + delta, fontSize * 0.07f, color);
                }
                else session.FillCircle(center, fontSize * 0.1f, color);
            }
        }
        if (box.Paragraph.Tints is { } tints && span != null)
        {
            DrawTinted(point, fontFace, fontSize, glyphs, bidiLevel, clusterMapIndices, (int)characterIndex - box.Prefix, textString.Length, tints);
            return;
        }
        void Paint(CanvasDrawingSession target, CanvasGlyph[] letters)
        {
            if (span?.Look is { } look && (look.Shadow != null || look.Glow != null || look.LegacyShadow))
            {
                using var layer = new CanvasCommandList(target);
                using (var drawing = layer.CreateDrawingSession())
                    drawing.DrawGlyphRun(point, fontFace, fontSize, letters, isSideways, bidiLevel, Brush(color));
                void Cast(TextEffect effect)
                {
                    using var shadow = new ShadowEffect { Source = layer, ShadowColor = effect.Ink,
                        BlurAmount = Math.Min(250, effect.Blur * ParagraphBox.PX / 2) };
                    var original = target.Transform;
                    target.Transform = Matrix3x2.CreateTranslation(effect.X * ParagraphBox.PX, effect.Y * ParagraphBox.PX) * original;
                    try { target.DrawImage(shadow); }
                    finally { target.Transform = original; }
                }
                if (look.Shadow is { } offset) Cast(offset);
                else if (look.LegacyShadow) Cast(new TextEffect(1, 1, 1, Color.FromArgb(115, color.R, color.G, color.B)));
                if (look.Glow is { } halo) Cast(halo);
            }
            if (span?.Look.Reflection is { } mirror && mirror.ScaleX != 0 && mirror.ScaleY != 0)
            {
                using var layer = new CanvasCommandList(target);
                using (var drawing = layer.CreateDrawingSession()) DrawInk(drawing, letters);
                var bounds = layer.GetBounds(target);
                if (bounds.Width > 0 && bounds.Height > 0)
                {
                    var anchor = new Vector2((float)(bounds.X + bounds.Width * mirror.AnchorX), (float)(bounds.Y + bounds.Height * mirror.AnchorY));
                    var transform = Matrix3x2.CreateTranslation(-anchor)
                        * new Matrix3x2(mirror.ScaleX, mirror.SkewY, mirror.SkewX, mirror.ScaleY, 0, 0)
                        * Matrix3x2.CreateTranslation(anchor + new Vector2(mirror.X, mirror.Y) * ParagraphBox.PX);
                    using var reflected = new Transform2DEffect { Source = layer, TransformMatrix = transform };
                    var frame = reflected.GetBounds(target);
                    using var mask = new CanvasCommandList(target);
                    using (var drawing = mask.CreateDrawingSession())
                    {
                        Color Alpha(float value) => Color.FromArgb((byte)Math.Round(value * 255), 255, 255, 255);
                        var fade = new Shape { GradientAngle = mirror.FadeAngle };
                        using var brush = ShapePainter.GradientBrush(drawing, fade, frame,
                            [(mirror.Start, Alpha(mirror.StartAlpha)), (mirror.End, Alpha(mirror.EndAlpha))], Matrix3x2.Identity);
                        drawing.FillRectangle(frame, brush);
                    }
                    using var blurred = new GaussianBlurEffect { Source = reflected, BlurAmount = mirror.Blur * ParagraphBox.PX / 2 };
                    using var faded = new AlphaMaskEffect { Source = blurred, AlphaMask = mask };
                    target.DrawImage(faded);
                }
            }
            DrawInk(target, letters);
        }
        void DrawInk(CanvasDrawingSession target, CanvasGlyph[] letters)
        {
            if (span?.Look is { } style && (style.Outline || style.Stroke != null || style.Gradient != null))
            {
                using var path = CanvasGeometry.CreateGlyphRun(target, point, fontFace, fontSize, letters, isSideways, bidiLevel, measuringMode, glyphOrientation);
                if (style.Gradient?.Stops is { Count: > 1 } stops)
                {
                    using var fill = ShapePainter.GradientBrush(target, style.Gradient, path.ComputeBounds(), stops, Matrix3x2.Identity);
                    target.FillGeometry(path, fill);
                }
                else if (!style.Outline) target.FillGeometry(path, color);
                if (style.StrokeGradient?.Stops is { Count: > 1 } edge && style.StrokeWidth > 0)
                {
                    using var ink = ShapePainter.GradientBrush(target, style.StrokeGradient, path.ComputeBounds(), edge, Matrix3x2.Identity);
                    target.DrawGeometry(path, ink, style.StrokeWidth * ParagraphBox.PX);
                }
                else if (style.Stroke is { } stroke && style.StrokeWidth > 0) target.DrawGeometry(path, stroke, style.StrokeWidth * ParagraphBox.PX);
                else if (style.Outline) target.DrawGeometry(path, color, fontSize * 0.03f);
                return;
            }
            target.DrawGlyphRun(point, fontFace, fontSize, letters, isSideways, bidiLevel, Brush(color));
        }
        if (box.WritingDirection is { } direction && !isSideways && bidiLevel % 2 == 0)
        {
            var original = session.Transform;
            var angle = direction == "btLr" ? MathF.PI / 2 : -MathF.PI / 2;
            int character = 0;
            for (int i = 0; i < glyphs.Length; i++)
            {
                if (clusterMapIndices == null || clusterMapIndices.Length == 0) character = i;
                else while (character + 1 < clusterMapIndices.Length && clusterMapIndices[character + 1] <= i) character++;
                var c = character < textString.Length ? textString[character] : ' ';
                var upright = direction is "tbRlV" or "tbLrV" || c is >= '\u2E80' and <= '\uA4CF' or >= '\uAC00' and <= '\uD7AF'
                    or >= '\uF900' and <= '\uFAFF' or >= '\uFF01' and <= '\uFFEF' || char.IsHighSurrogate(c);
                var advance = glyphs[i].Advance;
                if (upright)
                {
                    var center = point + new Vector2(advance / 2, -fontSize * 0.38f);
                    session.Transform = Matrix3x2.CreateRotation(angle, center) * original;
                }
                try { Paint(session, [glyphs[i]]); }
                finally { session.Transform = original; }
                point.X += advance;
            }
            return;
        }
        if (span?.WidthFactor is float scale && scale != 1 && !isSideways)
        {
            var original = session.Transform;
            var scaled = (CanvasGlyph[])glyphs.Clone();
            for (int i = 0; i < scaled.Length; i++) scaled[i].Advance /= scale;
            session.Transform = Matrix3x2.CreateScale(scale, 1, point) * original;
            try { Paint(session, scaled); }
            finally { session.Transform = original; }
            return;
        }
        Paint(session, glyphs);
    }

    /// Source code is one run a line, coloured a token at a time.
    void DrawTinted(
        Vector2 point, CanvasFontFace fontFace, float fontSize, CanvasGlyph[] glyphs, uint bidiLevel, int[] clusters, int start, int length,
        List<(int Start, int Length, Color Color)> tints)
    {
        var glyphStart = 0;
        while (glyphStart < glyphs.Length)
        {
            var character = start + CharacterOf(clusters, glyphStart, length);
            var color = TextColor;
            var until = int.MaxValue;
            foreach (var tint in tints)
            {
                if (character >= tint.Start && character < tint.Start + tint.Length)
                {
                    color = tint.Color;
                    until = tint.Start + tint.Length;
                    break;
                }
                if (tint.Start > character) until = Math.Min(until, tint.Start);
            }
            var glyphEnd = glyphStart + 1;
            while (glyphEnd < glyphs.Length && start + CharacterOf(clusters, glyphEnd, length) < until) glyphEnd++;
            var piece = glyphs[glyphStart..glyphEnd];
            session.DrawGlyphRun(point, fontFace, fontSize, piece, false, bidiLevel, Brush(color));
            foreach (var glyph in piece) point.X += glyph.Advance;
            glyphStart = glyphEnd;
        }
    }

    internal static IEnumerable<float> MarkCenters(string text, int[]? clusters, CanvasGlyph[] glyphs)
    {
        var x = 0f;
        var glyph = 0;
        for (var at = 0; at < text.Length && glyph < glyphs.Length;)
        {
            var next = at + System.Globalization.StringInfo.GetNextTextElementLength(text, at);
            var end = clusters != null && next < clusters.Length ? Math.Min(clusters[next], glyphs.Length)
                : next == text.Length ? glyphs.Length : glyph + 1;
            var start = x;
            while (glyph < end) x += glyphs[glyph++].Advance;
            if (x > start && Rune.TryGetRuneAt(text, at, out var rune) && !Rune.IsWhiteSpace(rune)
                && !Rune.IsPunctuation(rune) && !Rune.IsControl(rune)) yield return (x + start) / 2;
            at = next;
        }
    }

    static int CharacterOf(int[] clusters, int glyph, int length)
    {
        if (clusters == null) return Math.Min(glyph, length);
        for (var index = 0; index < clusters.Length; index++) if (clusters[index] >= glyph) return index;
        return length;
    }

    public void DrawStrikethrough(
        Vector2 point, float strikethroughWidth, float strikethroughThickness, float strikethroughOffset, CanvasTextDirection textDirection,
        object brush, CanvasTextMeasuringMode textMeasuringMode, string localeName, CanvasGlyphOrientation glyphOrientation)
    {
        var span = SpanOf(brush);
        var y = point.Y + strikethroughOffset + (span?.Shift ?? 0);
        var color = ColorOf(span);
        if (span?.Look.Strike == 2)
        {
            session.FillRectangle(point.X, y - strikethroughThickness, strikethroughWidth, strikethroughThickness, color);
            session.FillRectangle(point.X, y + strikethroughThickness, strikethroughWidth, strikethroughThickness, color);
            return;
        }
        session.FillRectangle(point.X, y, strikethroughWidth, strikethroughThickness, color);
    }

    public void DrawUnderline(
        Vector2 point, float underlineWidth, float underlineThickness, float underlineOffset, float runHeight, CanvasTextDirection textDirection,
        object brush, CanvasTextMeasuringMode textMeasuringMode, string localeName, CanvasGlyphOrientation glyphOrientation)
    {
        var span = SpanOf(brush);
        var color = span?.Run.Revision == null && span?.Look.UnderlineColor is { } own ? own.For(Dark) : ColorOf(span);
        var y = point.Y + underlineOffset;
        var kind = span?.Look.Underline?.ToLowerInvariant() ?? "";
        if (kind.Contains("double"))
        {
            session.FillRectangle(point.X, y, underlineWidth, underlineThickness, color);
            session.FillRectangle(point.X, y + underlineThickness * 2, underlineWidth, underlineThickness, color);
        }
        else if (kind.Contains("dot") || kind.Contains("dash"))
        {
            using var style = new Microsoft.Graphics.Canvas.Geometry.CanvasStrokeStyle
            {
                DashStyle = kind.Contains("dot") ? Microsoft.Graphics.Canvas.Geometry.CanvasDashStyle.Dot : Microsoft.Graphics.Canvas.Geometry.CanvasDashStyle.Dash,
            };
            session.DrawLine(point.X, y + underlineThickness / 2, point.X + underlineWidth, y + underlineThickness / 2, color, underlineThickness, style);
        }
        else
        {
            session.FillRectangle(point.X, y, underlineWidth, kind.Contains("thick") ? underlineThickness * 2 : underlineThickness, color);
        }
    }

    internal static CanvasTextFormat AnnotationFormat(RunLook look, float size) => new()
    {
        FontFamily = look.Family ?? "Segoe UI", FontSize = size, WordWrapping = CanvasWordWrapping.NoWrap,
        FontWeight = new FontWeight { Weight = (ushort)(look.Bold ? 700 : 400) },
        FontStyle = look.Italic ? FontStyle.Italic : FontStyle.Normal,
    };

    internal static CanvasTextFormat MathFormat(float size, bool italic) => new()
    {
        FontFamily = "Cambria Math", FontSize = size, WordWrapping = CanvasWordWrapping.NoWrap,
        FontStyle = italic ? FontStyle.Italic : FontStyle.Normal,
    };

    void DrawMath(Vector2 point, EquationBox equation, Color ink)
    {
        var transform = session.Transform;
        try
        {
            foreach (var mark in equation.Marks)
            {
                float x = point.X + mark.X, y = point.Y + equation.Above + mark.Y;
                if (mark.Text.Length == 0)
                {
                    if (mark.Diagonal == 0) session.FillRectangle(x, y, mark.Width, mark.Height, ink);
                    else session.DrawLine(x, y + (mark.Diagonal < 0 ? mark.Height : 0), x + mark.Width,
                        y + (mark.Diagonal > 0 ? mark.Height : 0), ink, Math.Abs(mark.Diagonal));
                    continue;
                }
                using var format = MathFormat(mark.Size, mark.Italic);
                session.Transform = Matrix3x2.CreateScale(mark.ScaleX, mark.ScaleY) * Matrix3x2.CreateTranslation(x, y) * transform;
                session.DrawText(mark.Text, 0, 0, ink, format);
                session.Transform = transform;
            }
        }
        finally { session.Transform = transform; }
    }

    public void DrawInlineObject(Vector2 point, ICanvasTextInlineObject inlineObject, bool isSideways, bool isRightToLeft, object brush, CanvasGlyphOrientation glyphOrientation)
    {
        var span = box.Spans.FirstOrDefault(candidate => ReferenceEquals(candidate.Box, inlineObject));
        if (span?.Combined is { } parts)
        {
            var original = session.Transform;
            try
            {
                if (span.RotationScale > 0)
                {
                    var up = box.WritingDirection == "btLr";
                    var offset = up ? new Vector2((float)inlineObject.Size.Width, 0) : new Vector2(0, (float)inlineObject.Size.Height);
                    session.Transform = Matrix3x2.CreateScale(span.RotationScale, 1)
                        * Matrix3x2.CreateRotation(up ? MathF.PI / 2 : -MathF.PI / 2)
                        * Matrix3x2.CreateTranslation(point + offset) * original;
                    point = Vector2.Zero;
                }
                foreach (var part in parts)
                {
                    var style = box.LookAt(part.Piece.Style);
                    using var format = AnnotationFormat(style, (float)style.Size * ParagraphBox.PX * part.Scale);
                    session.DrawText(part.Piece.Text, point.X + part.X, point.Y + part.Y, style.Color?.For(Dark) ?? TextColor, format);
                }
            }
            finally { session.Transform = original; }
            return;
        }
        if (span?.Ruby is { } ruby && span.Run.Guide is { } guide)
        {
            using var body = AnnotationFormat(span.Look, span.Size);
            using var annotation = AnnotationFormat(ruby.Look, (float)ruby.Look.Size * ParagraphBox.PX);
            session.DrawText(span.Run.Text, point.X + ruby.BaseX, point.Y + ruby.BaseY, span.Look.Color?.For(Dark) ?? TextColor, body);
            session.DrawText(guide.Text, point.X + ruby.GuideX, point.Y, ruby.Look.Color?.For(Dark) ?? TextColor, annotation);
            return;
        }
        if (span?.Equation is { } equation)
        {
            DrawMath(point, equation, span.Look.Color?.For(Dark) ?? TextColor);
            return;
        }
        if (span?.Run.Picture is not { } picture) return;
        var size = inlineObject.Size;
        DrawPicture(session, picture, new Rect(
            point.X + span.PastLeft, point.Y + span.PastTop,
            Math.Max(0, size.Width - span.PastLeft - span.PastRight), Math.Max(0, size.Height - span.PastTop - span.PastBottom)));
    }

    static CanvasCommandList? EdgeMask(CanvasDrawingSession session, Rect rect, float radius, bool horizontal)
    {
        if (radius <= 0 || rect.Width <= 0 || rect.Height <= 0) return null;
        var mask = new CanvasCommandList(session);
        using var drawing = mask.CreateDrawingSession();
        var fade = Math.Min(0.5f, radius / (float)(horizontal ? rect.Width : rect.Height));
        var solid = Color.FromArgb(255, 255, 255, 255);
        CanvasGradientStop[] stops = [
            new() { Position = 0, Color = default }, new() { Position = fade, Color = solid },
            new() { Position = 1 - fade, Color = solid }, new() { Position = 1, Color = default },
        ];
        using var brush = new CanvasLinearGradientBrush(drawing, stops)
        {
            StartPoint = new Vector2((float)rect.Left, (float)rect.Top),
            EndPoint = new Vector2((float)(horizontal ? rect.Right : rect.Left), (float)(horizontal ? rect.Top : rect.Bottom)),
        };
        drawing.FillRectangle(rect, brush);
        return mask;
    }

    /// A picture, or the shapes it stands for, in a frame.
    public void DrawPicture(CanvasDrawingSession session, Picture picture, Rect rect)
    {
        if (picture.Shapes != null)
        {
            ShapePainter.Draw(session, picture, rect, Dark, DrawPicture);
            return;
        }
        if (picture.Chart != null)
        {
            ChartPainter.Draw(session, picture, rect, PictureSource);
            return;
        }
        if (picture.Object != null)
        {
            var fill = picture.Fill?.For(Dark) ?? (Dark ? Color.FromArgb(255, 48, 48, 48) : Color.FromArgb(255, 240, 240, 240));
            var line = picture.Line?.For(Dark) ?? (Dark ? Color.FromArgb(255, 110, 110, 110) : Color.FromArgb(255, 180, 180, 180));
            session.FillRectangle(rect, fill);
            session.DrawRectangle(rect, line, 1);
            if (!string.IsNullOrEmpty(picture.Text))
            {
                using var format = new CanvasTextFormat
                {
                    FontSize = 13, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center,
                    WordWrapping = CanvasWordWrapping.Wrap, TrimmingGranularity = CanvasTextTrimmingGranularity.Character,
                };
                session.DrawText(picture.Text, rect, TextColor, format);
            }
            return;
        }
        if (PictureSource(picture) is { } bitmap)
        {
            var source = bitmap.Bounds;
            if (picture.Crop is { } crop && crop[0] + crop[2] < 1 && crop[1] + crop[3] < 1)
                source = new Rect(source.Width * crop[0], source.Height * crop[1],
                    source.Width * (1 - crop[0] - crop[2]), source.Height * (1 - crop[1] - crop[3]));
            var original = session.Transform;
            if (picture.Rotation != 0 || picture.FlipH || picture.FlipV)
            {
                var center = new Vector2((float)(rect.X + rect.Width / 2), (float)(rect.Y + rect.Height / 2));
                var angle = picture.Rotation * MathF.PI / 180;
                var c = Math.Abs(MathF.Cos(angle));
                var s = Math.Abs(MathF.Sin(angle));
                var fit = (float)Math.Min(rect.Width / Math.Max(1, rect.Width * c + rect.Height * s),
                    rect.Height / Math.Max(1, rect.Width * s + rect.Height * c));
                session.Transform = Matrix3x2.CreateScale(picture.FlipH ? -fit : fit, picture.FlipV ? -fit : fit, center)
                    * Matrix3x2.CreateRotation(angle, center) * original;
            }
            void Paint(CanvasDrawingSession drawing)
            {
                using var mask = picture.FrameStyle is { } styleShape && (styleShape.Outline != null || styleShape.Geometry != "rect")
                    ? ShapePainter.FramePath(drawing, styleShape, rect) : null;
                using var clip = mask != null ? drawing.CreateLayer(1, mask) : null;
                if (picture.ColorMatrix is { Length: 20 } m)
                {
                    using var adjusted = new ColorMatrixEffect
                    {
                        Source = bitmap, ClampOutput = true,
                        ColorMatrix = new Matrix5x4
                        {
                            M11 = m[0], M12 = m[5], M13 = m[10], M14 = m[15],
                            M21 = m[1], M22 = m[6], M23 = m[11], M24 = m[16],
                            M31 = m[2], M32 = m[7], M33 = m[12], M34 = m[17],
                            M41 = m[3], M42 = m[8], M43 = m[13], M44 = m[18],
                            M51 = m[4], M52 = m[9], M53 = m[14], M54 = m[19],
                        },
                    };
                    drawing.DrawImage(adjusted, rect, source, 1, CanvasImageInterpolation.HighQualityCubic);
                }
                else drawing.DrawImage(bitmap, rect, source, 1, CanvasImageInterpolation.HighQualityCubic);
                if (picture.FrameStyle is { Line: Color line } frame)
                {
                    float width = (float)Math.Min(frame.LineWidth * ParagraphBox.PX, Math.Min(rect.Width, rect.Height) / 2);
                    using var style = new CanvasStrokeStyle();
                    if (frame.Dashes is { Length: > 0 } dashes) style.CustomDashStyle = dashes.Select(d => (float)d).ToArray();
                    if (mask != null) drawing.DrawGeometry(mask, line, width * 2, style);
                    else drawing.DrawRectangle(new Rect(rect.X + width / 2, rect.Y + width / 2,
                        rect.Width - width, rect.Height - width), line, width, style);
                }
            }
            try
            {
                if (picture.SoftEdge <= 0 && picture.FrameStyle?.HasShadow != true) Paint(session);
                else
                {
                    using var layer = new CanvasCommandList(session);
                    using (var drawing = layer.CreateDrawingSession()) Paint(drawing);
                    using var horizontal = EdgeMask(session, rect, picture.SoftEdge * ParagraphBox.PX, true);
                    using var vertical = EdgeMask(session, rect, picture.SoftEdge * ParagraphBox.PX, false);
                    using var first = horizontal == null ? null : new AlphaMaskEffect { Source = layer, AlphaMask = horizontal };
                    using var second = vertical == null ? null : new AlphaMaskEffect { Source = first, AlphaMask = vertical };
                    ICanvasImage content = second is null ? layer : second;
                    if (picture.FrameStyle is { HasShadow: true } frame)
                    {
                        using var shadow = new ShadowEffect { Source = content, ShadowColor = frame.ShadowColor,
                            BlurAmount = (float)Math.Min(250, frame.ShadowBlur * ParagraphBox.PX / 2) };
                        var offset = new Vector2((float)frame.ShadowX * ParagraphBox.PX, (float)frame.ShadowY * ParagraphBox.PX);
                        if (frame.ShadowTurns) offset = Vector2.TransformNormal(offset, Matrix3x2.CreateRotation(picture.Rotation * MathF.PI / 180));
                        var transform = session.Transform;
                        session.Transform = transform * Matrix3x2.CreateTranslation(Vector2.TransformNormal(offset, original));
                        session.DrawImage(shadow);
                        session.Transform = transform;
                    }
                    session.DrawImage(content);
                }
            }
            finally { session.Transform = original; }
        }
        else
        {
            session.FillRectangle(rect, Dark ? Color.FromArgb(255, 48, 48, 48) : Color.FromArgb(255, 236, 236, 236));
        }
    }
}
