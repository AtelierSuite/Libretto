using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Windows.UI;

namespace Libretto.Pages;

/// A colour for light appearance and its counterpart for dark, as the engine pairs them.
public readonly record struct Tone(Color Light, Color Dark)
{
    public Color For(bool dark) => dark ? Dark : Light;

    public static Tone? Parse(JsonElement parent, string key)
    {
        if (!parent.TryGetProperty(key, out var pair) || pair.ValueKind != JsonValueKind.Array || pair.GetArrayLength() < 2) return null;
        return new Tone(Hex(pair[0].GetString()), Hex(pair[1].GetString()));
    }

    public static Color Hex(string? text)
    {
        var hex = (text ?? "").TrimStart('#');
        if (hex.Length < 6 || !uint.TryParse(hex[^6..], System.Globalization.NumberStyles.HexNumber, null, out var value)) return Color.FromArgb(255, 0, 0, 0);
        return Color.FromArgb(255, (byte)(value >> 16), (byte)(value >> 8), (byte)value);
    }
}

public readonly record struct BorderLine(float Width, Tone Color, string Style, float Space)
{
    public static BorderLine Parse(JsonElement edge) => new(
        edge.GetProperty("w").GetSingle(), Tone.Parse(edge, "c") ?? default,
        edge.TryGetProperty("s", out var style) ? style.GetString() ?? "solid" : "solid",
        edge.TryGetProperty("p", out var space) ? space.GetSingle() : 0);

    public float[]? Dashes => Style switch
    {
        "dotted" => [1, 1],
        "dashed" => [3, 2],
        _ => null,
    };
}

public sealed record Shading(string Cells, Tone Foreground, Tone Background)
{
    public static Shading? Parse(JsonElement parent) =>
        parent.TryGetProperty("pattern", out var pattern) && pattern.GetProperty("cells").GetString() is { Length: 64 } cells
        && Tone.Parse(pattern, "fg") is Tone ink && Tone.Parse(pattern, "bg") is Tone paper ? new(cells, ink, paper) : null;
}

public readonly record struct TextEffect(float X, float Y, float Blur, Color Ink)
{
    public static TextEffect? Parse(JsonElement item, string name)
    {
        if (!item.TryGetProperty(name, out var effect)) return null;
        var ink = Tone.Hex(effect.GetProperty("c").GetString());
        ink.A = (byte)Math.Round(effect.GetProperty("a").GetDouble() * 255);
        return new TextEffect(effect.GetProperty("x").GetSingle(), effect.GetProperty("y").GetSingle(),
            effect.GetProperty("b").GetSingle(), ink);
    }
}

public sealed record TextReflection(float Start, float End, float StartAlpha, float EndAlpha, float FadeAngle,
    float X, float Y, float Blur, float ScaleX, float ScaleY, float SkewX, float SkewY, float AnchorX, float AnchorY)
{
    public static TextReflection Parse(JsonElement mirror)
    {
        float Read(string key) => mirror.GetProperty(key).GetSingle();
        return new(Read("start"), Read("end"), Read("a"), Read("b"), Read("angle"), Read("x"), Read("y"), Read("blur"),
            Read("sx"), Read("sy"), Read("kx"), Read("ky"), Read("ax"), Read("ay"));
    }
}

public sealed class RunLook
{
    public string? Family;
    public double Size = 11;
    public bool Bold, Italic, Caps, SmallCaps, Outline, LegacyShadow;
    public TextEffect? Shadow, Glow;
    public TextReflection? Reflection;
    public Shape? Gradient, StrokeGradient;
    public string? GradientKey, StrokeGradientKey;
    public Color? Stroke;
    public float StrokeWidth, InkAlpha = 1;
    public string? Underline, Emphasis;
    public Tone? UnderlineColor, Highlight, Shade, Color;
    public BorderLine? Border;
    public int Strike;
    public string? Vertical;
    public double Position, Spacing;
    public float ScaleX = 1, FitWidth;
    public string? FitId;
    public bool? Kerning;
    public (string Tag, bool Enabled)[] Features = [];
    public string? Stack;

    public static RunLook Parse(JsonElement e)
    {
        var look = new RunLook();
        if (e.TryGetProperty("f", out var f)) look.Stack = f.GetString();
        look.Family = Fonts.Resolve(look.Stack);
        if (e.TryGetProperty("z", out var z)) look.Size = z.GetDouble();
        look.Bold = On(e, "b");
        look.Italic = On(e, "i");
        look.Caps = On(e, "caps");
        look.SmallCaps = On(e, "sc");
        look.Outline = On(e, "o");
        if (e.TryGetProperty("grad", out var gradient))
        {
            look.GradientKey = gradient.GetRawText();
            look.Gradient = new Shape();
            look.Gradient.ReadGradient(gradient);
        }
        if (e.TryGetProperty("inkAlpha", out var alpha)) look.InkAlpha = alpha.GetSingle();
        if (e.TryGetProperty("stroke", out var stroke))
        {
            var ink = Tone.Hex(stroke.GetProperty("c").GetString());
            ink.A = (byte)Math.Round(stroke.GetProperty("a").GetDouble() * 255);
            look.Stroke = ink;
            look.StrokeWidth = stroke.GetProperty("w").GetSingle();
            if (stroke.TryGetProperty("grad", out var edge))
            {
                look.StrokeGradientKey = edge.GetRawText();
                look.StrokeGradient = new Shape();
                look.StrokeGradient.ReadGradient(edge);
            }
        }
        if (e.TryGetProperty("reflection", out var mirror)) look.Reflection = TextReflection.Parse(mirror);
        look.LegacyShadow = On(e, "sh");
        look.Shadow = TextEffect.Parse(e, "shadow");
        look.Glow = TextEffect.Parse(e, "glow");
        if (e.TryGetProperty("scaleX", out var sx)) look.ScaleX = sx.GetSingle();
        if (e.TryGetProperty("fitWidth", out var fit)) look.FitWidth = fit.GetSingle();
        if (e.TryGetProperty("fitId", out var id)) look.FitId = id.GetString();
        if (e.TryGetProperty("kern", out var kern)) look.Kerning = kern.GetBoolean();
        if (e.TryGetProperty("features", out var features))
            look.Features = features.EnumerateObject().Where(f => f.Name.Length == 4)
                .OrderBy(f => f.Name, StringComparer.Ordinal).Select(f => (f.Name, f.Value.GetBoolean())).ToArray();
        if (e.TryGetProperty("em", out var em) && em.GetString() is "dot" or "circle" or "comma" or "underDot")
            look.Emphasis = em.GetString();
        if (e.TryGetProperty("u", out var u)) look.Underline = u.GetString();
        if (e.TryGetProperty("x", out var x)) look.Strike = x.GetInt32();
        if (e.TryGetProperty("v", out var v)) look.Vertical = v.GetString();
        if (e.TryGetProperty("pos", out var pos)) look.Position = pos.GetDouble();
        if (e.TryGetProperty("ls", out var ls)) look.Spacing = ls.GetDouble();
        if (e.TryGetProperty("border", out var border)) look.Border = BorderLine.Parse(border);
        look.UnderlineColor = Tone.Parse(e, "uc");
        look.Highlight = Tone.Parse(e, "hl");
        look.Shade = Tone.Parse(e, "sd");
        look.Color = Tone.Parse(e, "c");
        return look;
    }

    static bool On(JsonElement e, string key) => e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.True;

    public RunLook Clone() => (RunLook)MemberwiseClone();

    public string Key => $"{Family}|{Size}|{Bold}|{Italic}|{Caps}|{SmallCaps}|{Outline}|{Stroke}|{StrokeWidth}|{GradientKey}|{StrokeGradientKey}|{InkAlpha}|{LegacyShadow}|{Reflection}|{Shadow}|{Glow}|{Emphasis}|{Underline}|{UnderlineColor}|{Border}|{Highlight}|{Shade}|{Color}|{Strike}|{Vertical}|{Position}|{Spacing}|{ScaleX}|{FitWidth}|{FitId}|{Kerning}|{string.Join(",", Features)}";
}

public enum RunKind { Text, Tab, Break, Page, Column, Image, Token }

public sealed class Picture
{
    public string? SvgId;
    public float[]? ColorMatrix;
    public Shape? FrameStyle;
    public float SoftEdge;
    public uint StackingOrder;
    public bool AllowsOverlap = true;
    public string? Id;
    public double Width, Height;
    public string? Object, Text, Alt;
    public float Rotation;
    public bool FlipH, FlipV;
    public double[]? Crop;
    public Tone? Fill, Line;
    /// How text goes around it, when it floats: square, tight, through, topAndBottom, behindText, inFrontOfText.
    public string? Wrap;
    public string? Align, VerticalAnchor, Side;
    public double OffsetX, OffsetY;
    public bool FromPage;
    public int? FixedPage;
    public double[] Distances = [0, 0, 9, 9];
    /// What text keeps clear of when it wraps to the picture's outline: left, top, right, bottom, in points from its corner.
    public double[][]? Bands;
    public Chart? Chart;
    public List<Shape>? Shapes;
    /// The size the shapes' frames are in, for a group; none when there is one shape filling the picture.
    public double GroupWidth, GroupHeight;
    public bool IsDiagram;

    public bool Floats => Wrap != null && Wrap != "inline";

    public static Picture Parse(JsonElement r)
    {
        var picture = new Picture
        {
            Width = r.GetProperty("w").GetDouble(), Height = r.GetProperty("h").GetDouble(),
            FrameStyle = r.TryGetProperty("frameStyle", out var style) ? Shape.Parse(style) : null,
            SoftEdge = r.TryGetProperty("softEdge", out var softEdge) ? softEdge.GetSingle() : 0,
            ColorMatrix = r.TryGetProperty("matrix", out var matrix) ? matrix.EnumerateArray().Select(v => v.GetSingle()).ToArray() : null,
            SvgId = r.TryGetProperty("svg", out var svg) ? svg.GetString() : null,
            Id = r.TryGetProperty("id", out var id) ? id.GetString() : null,
            Alt = r.TryGetProperty("alt", out var alt) ? alt.GetString() : null,
            Rotation = r.TryGetProperty("rot", out var angle) ? angle.GetSingle() : 0,
            FlipH = r.TryGetProperty("fh", out _), FlipV = r.TryGetProperty("fv", out _),
            Object = r.TryGetProperty("obj", out var kind) ? kind.GetString() : null,
            Text = r.TryGetProperty("text", out var text) ? text.GetString() : null,
            Fill = Tone.Parse(r, "fill"), Line = Tone.Parse(r, "line"),
            StackingOrder = r.TryGetProperty("order", out var order) ? order.GetUInt32() : 0,
            AllowsOverlap = !r.TryGetProperty("overlap", out var overlap) || overlap.GetBoolean(),
            Wrap = r.TryGetProperty("wrap", out var wrap) ? wrap.GetString() : null,
            Align = r.TryGetProperty("align", out var align) ? align.GetString() : null,
            VerticalAnchor = r.TryGetProperty("fa", out var anchor) ? anchor.GetString() : null,
            Side = r.TryGetProperty("ws", out var side) ? side.GetString() : null,
            OffsetX = r.TryGetProperty("fx", out var x) ? x.GetDouble() : 0,
            OffsetY = r.TryGetProperty("fy", out var y) ? y.GetDouble() : 0,
            FromPage = r.TryGetProperty("fp", out _),
            FixedPage = r.TryGetProperty("fixedPage", out var fixedPage) ? fixedPage.GetInt32() : null,
        };
        if (r.TryGetProperty("crop", out var crop) && crop.GetArrayLength() == 4)
            picture.Crop = crop.EnumerateArray().Select(value => value.GetDouble()).ToArray();
        if (r.TryGetProperty("wd", out var distances) && distances.GetArrayLength() == 4) picture.Distances = distances.EnumerateArray().Select(value => value.GetDouble()).ToArray();
        if (r.TryGetProperty("wb", out var bands)) picture.Bands = bands.EnumerateArray().Select(band => band.EnumerateArray().Select(value => value.GetDouble()).ToArray()).Where(band => band.Length == 4).ToArray();
        if (r.TryGetProperty("chart", out var chart)) picture.Chart = Chart.Parse(chart);
        if (r.TryGetProperty("shape", out var shape)) picture.Shapes = [Shape.Parse(shape)];
        else if (r.TryGetProperty("group", out var group))
        {
            picture.GroupWidth = group.GetProperty("w").GetDouble();
            picture.GroupHeight = group.GetProperty("h").GetDouble();
            picture.Shapes = group.GetProperty("shapes").EnumerateArray().Select(Shape.Parse).ToList();
        }
        else if (r.TryGetProperty("diagram", out var diagram))
        {
            picture.IsDiagram = true;
            picture.Shapes = diagram.EnumerateArray().Select(Shape.Parse).ToList();
        }
        return picture;
    }
}

/// A chart, from the values the document keeps of it.
public sealed class Chart
{
    public readonly record struct Marker(int Index, double X, double Y, double Size);
    public readonly record struct Candle(int Index, double High, double Low, double Close, double? Open, double Width, Color Fill);
    public List<Candle> Candles = new();
    public record DataLabel(string Text, double X, double Y, int DX, int DY, double ShiftX, double ShiftY,
                            bool EdgeX, bool EdgeY, double StartX, double StartY, Color Ink, float Weight);
    public List<DataLabel> DataLabels = new();
    public bool OutsideLabels;
    public List<Color> BandColors = new();
    public List<string> BandRanges = new();
    public List<double[]> SurfaceMarks = new();
    public List<(double X, double Y, string Text)> SurfaceLabels = new();
    public string[] XTickLabels = [], YTickLabels = [], SecondaryTickLabels = [];
    public double[] XTicks = [], YTicks = [], SecondaryTicks = [];
    public double[] XTickPositions = [], YTickPositions = [], SecondaryTickPositions = [];

    public sealed record PointSymbol(string Name, float Size, bool Hollow, float Stroke, Color? Fill, Color? Outline, Picture? Image, System.Numerics.Vector2[] Vertices)
    {
        public static PointSymbol Read(JsonElement item) => new(
            item.GetProperty("name").GetString()!, item.GetProperty("size").GetSingle(),
            item.GetProperty("hollow").GetBoolean(), item.GetProperty("stroke").GetSingle(),
            item.TryGetProperty("fill", out var fill) ? Tone.Hex(fill.GetString()) : null,
            item.TryGetProperty("outline", out var outline) ? Tone.Hex(outline.GetString()) : null,
            item.TryGetProperty("picture", out var media) ? new Picture { Id = media.GetString() } : null,
            item.GetProperty("vertices").EnumerateArray().Select(p => new System.Numerics.Vector2(p[0].GetSingle(), p[1].GetSingle())).ToArray());
    }

    public sealed class Series
    {
        public PointSymbol? Symbol;
        public Dictionary<int, PointSymbol> Symbols = new();
        public double? BarWidth;
        public double BarOffset;
        public bool HideLine;
        public List<double[]>? LinePath;
        public HashSet<int> Missing = new();
        public List<Marker> Markers = new();
        public List<(double Start, double End)> Spans = new();
        public List<double[]> Segments = new();
        public string Name = "";
        public double[] Values = [];
        public Color? Color;
        public string? Kind;
        public Dictionary<int, Color> PointColors = new();
        public Shape? Gradient;
        public Dictionary<int, Shape> PointGradients = new();
        public Shape? GradientAt(int index) =>
            PointGradients.TryGetValue(index, out var style) ? style : PointColors.ContainsKey(index) ? null : Gradient;
    }

    public string Kind = "column";
    public sealed record AxisTitle(string Text, float X, float Y, float Width, float Size, float Rotation, bool Bold, Color Ink);
    public List<AxisTitle> AxisTitles = new();
    public double[] AxisFrame = [];
    public double[] LegendFrame = [];
    public double LegendInset;
    public Color? LegendFill, LegendBorder;
    public float LegendStroke;
    public sealed record LegendKey(int Index, double X, double Y, double Width, float Size, Color Ink, bool Bold, bool Italic, string Family);
    public List<LegendKey> LegendKeys = new();
    public sealed record HeadingRun(string Text, float Size, Color Ink, bool Bold, bool Italic, string Family);
    public sealed record HeadingLine(double Advance, HeadingRun[] Runs);
    public List<HeadingLine> HeadingLines = new();
    public double[] HeadingFrame = [];
    public double HeadingInset;
    public Color? HeadingFill, HeadingBorder;
    public float HeadingStroke;
    public string? Title, Legend;
    public List<string> Categories = new();
    public List<Series> AllSeries = new();
    public bool Stacked, PercentAxis, SecondaryPercentAxis;
    public bool ReversedCategories, CategoriesOnTicks;
    public int CategoryLabelInterval = 1;
    public double PieAspect = 1;
    public List<double[]> PieLines = new();
    public Color PieLineColor;
    public float PieLineWidth;
    public Shape? PieShading;
    public List<double[]> PieFaces = new();
    public float[] Radii = [];

    public static Chart Parse(JsonElement e)
    {
        var chart = new Chart
        {
            Kind = e.GetProperty("kind").GetString() ?? "column",
            Title = e.TryGetProperty("title", out var title) ? title.GetString() : null,
            Legend = e.TryGetProperty("legend", out var legend) ? legend.GetString() : null,
            Radii = e.TryGetProperty("radii", out var radii) ? radii.EnumerateArray().Select(r => r.GetSingle()).ToArray() : [],
            PercentAxis = e.TryGetProperty("percentAxis", out var percent) && percent.GetBoolean(),
            SecondaryPercentAxis = e.TryGetProperty("secondaryPercentAxis", out var secondaryPercent) && secondaryPercent.GetBoolean(),
            ReversedCategories = e.TryGetProperty("reversedCategories", out var reversed) && reversed.GetBoolean(),
            CategoriesOnTicks = e.TryGetProperty("categoriesOnTicks", out var onTicks) && onTicks.GetBoolean(),
            CategoryLabelInterval = e.TryGetProperty("categoryLabelInterval", out var interval) ? interval.GetInt32() : 1,
            Stacked = e.TryGetProperty("stacked", out var stacked) && stacked.ValueKind == JsonValueKind.True,
            Categories = e.GetProperty("cats").EnumerateArray().Select(name => name.GetString() ?? "").ToList(),
        };
        string[] TickLabels(string key) => e.TryGetProperty(key, out var names)
            ? names.EnumerateArray().Select(name => name.GetString() ?? "").ToArray() : [];
        double[] Positions(string key) => e.TryGetProperty(key, out var values)
            ? values.EnumerateArray().Select(n => n.GetDouble()).ToArray() : [];
        chart.AxisFrame = Positions("axisFrame");
        if (e.TryGetProperty("axisTitles", out var axisTitles))
            foreach (var item in axisTitles.EnumerateArray())
                chart.AxisTitles.Add(new(item.GetProperty("text").GetString()!, item.GetProperty("x").GetSingle(),
                    item.GetProperty("y").GetSingle(), item.GetProperty("width").GetSingle(), item.GetProperty("size").GetSingle(),
                    item.GetProperty("rotation").GetSingle(), item.GetProperty("bold").GetBoolean(), Tone.Hex(item.GetProperty("color").GetString())));
        if (e.TryGetProperty("heading", out var heading))
        {
            chart.HeadingFrame = heading.GetProperty("frame").EnumerateArray().Select(n => n.GetDouble()).ToArray();
            chart.HeadingInset = heading.GetProperty("inset").GetDouble();
            if (heading.TryGetProperty("fill", out var fill)) chart.HeadingFill = Tone.Hex(fill.GetString());
            if (heading.TryGetProperty("border", out var strokeColor))
            {
                chart.HeadingBorder = Tone.Hex(strokeColor.GetString());
                chart.HeadingStroke = heading.GetProperty("stroke").GetSingle();
            }
            foreach (var line in heading.GetProperty("lines").EnumerateArray())
            {
                var runs = line.GetProperty("runs").EnumerateArray().Select(run => new HeadingRun(
                    run[0].GetString() ?? "", run[1].GetSingle(), Tone.Hex(run[2].GetString()), run[3].GetBoolean(),
                    run[4].GetBoolean(), run[5].GetString() ?? "")).ToArray();
                chart.HeadingLines.Add(new(line.GetProperty("advance").GetDouble(), runs));
            }
        }
        chart.XTickPositions = Positions("xTickPositions");
        chart.YTickPositions = Positions("yTickPositions");
        chart.SecondaryTickPositions = Positions("secondaryTickPositions");
        chart.XTickLabels = TickLabels("xTickLabels");
        chart.YTickLabels = TickLabels("yTickLabels");
        chart.SecondaryTickLabels = TickLabels("secondaryTickLabels");
        if (e.TryGetProperty("xTicks", out var xs) && e.TryGetProperty("yTicks", out var ys))
        {
            chart.XTicks = xs.EnumerateArray().Select(x => x.GetDouble()).ToArray();
            chart.YTicks = ys.EnumerateArray().Select(y => y.GetDouble()).ToArray();
        }
        if (e.TryGetProperty("secondaryTicks", out var ticks))
            chart.SecondaryTicks = ticks.EnumerateArray().Select(x => x.GetDouble()).ToArray();
        if (e.TryGetProperty("legendLayout", out var keys))
        {
            chart.LegendFrame = keys.GetProperty("frame").EnumerateArray().Select(n => n.GetDouble()).ToArray();
            chart.LegendInset = keys.GetProperty("inset").GetDouble();
            if (keys.TryGetProperty("fill", out var background)) chart.LegendFill = Tone.Hex(background.GetString());
            if (keys.TryGetProperty("border", out var border))
            {
                chart.LegendBorder = Tone.Hex(border.GetString());
                chart.LegendStroke = keys.GetProperty("stroke").GetSingle();
            }
            foreach (var key in keys.GetProperty("entries").EnumerateArray())
                chart.LegendKeys.Add(new(key[0].GetInt32(), key[1].GetDouble(), key[2].GetDouble(), key[3].GetDouble(),
                    key[4].GetSingle(), Tone.Hex(key[5].GetString()), key[6].GetBoolean(), key[7].GetBoolean(), key[8].GetString() ?? ""));
        }
        if (e.TryGetProperty("labels", out var labels))
            foreach (var item in labels.EnumerateArray())
            {
                bool moved = item.GetArrayLength() >= 9, leader = item.GetArrayLength() >= 13;
                chart.DataLabels.Add(new(item[0].GetString() ?? "", item[1].GetDouble(), item[2].GetDouble(),
                    item[3].GetInt32(), item[4].GetInt32(), moved ? item[5].GetDouble() : 0, moved ? item[6].GetDouble() : 0,
                    moved && item[7].GetBoolean(), moved && item[8].GetBoolean(),
                    leader ? item[9].GetDouble() : 0, leader ? item[10].GetDouble() : 0,
                    leader ? Tone.Hex(item[11].GetString()) : default, leader ? item[12].GetSingle() : 0));
            }
        chart.OutsideLabels = e.TryGetProperty("outsideLabels", out var outside) && outside.GetBoolean();
        if (e.TryGetProperty("pieSplit", out var split))
        {
            chart.PieAspect = split.GetProperty("aspect").GetDouble();
            chart.PieLineColor = Tone.Hex(split.GetProperty("color").GetString());
            chart.PieLineWidth = split.GetProperty("width").GetSingle();
            foreach (var line in split.GetProperty("lines").EnumerateArray())
                chart.PieLines.Add(line.EnumerateArray().Select(n => n.GetDouble()).ToArray());
        }
        if (e.TryGetProperty("pieShading", out var shading))
        {
            chart.PieShading = new Shape();
            chart.PieShading.ReadGradient(shading);
        }
        if (e.TryGetProperty("pieFaces", out var faces))
            foreach (var face in faces.EnumerateArray())
                chart.PieFaces.Add(face.EnumerateArray().Select(n => n.GetDouble()).ToArray());
        if (e.TryGetProperty("surface", out var surface))
        {
            foreach (var color in surface.GetProperty("colors").EnumerateArray()) chart.BandColors.Add(Tone.Hex(color.GetString()));
            foreach (var range in surface.GetProperty("ranges").EnumerateArray()) chart.BandRanges.Add(range.GetString() ?? "");
            foreach (var mark in surface.GetProperty("marks").EnumerateArray())
                chart.SurfaceMarks.Add(mark.EnumerateArray().Select(n => n.GetDouble()).ToArray());
            foreach (var label in surface.GetProperty("labels").EnumerateArray())
                chart.SurfaceLabels.Add((label[0].GetDouble(), label[1].GetDouble(), label[2].GetString() ?? ""));
        }
        if (e.TryGetProperty("candles", out var candles))
            foreach (var c in candles.EnumerateArray())
                chart.Candles.Add(new(c.GetProperty("index").GetInt32(), c.GetProperty("high").GetDouble(),
                    c.GetProperty("low").GetDouble(), c.GetProperty("close").GetDouble(),
                    c.TryGetProperty("open", out var open) ? open.GetDouble() : null,
                    c.GetProperty("width").GetDouble(), Tone.Hex(c.GetProperty("fill").GetString())));
        foreach (var item in e.GetProperty("series").EnumerateArray())
        {
            var series = new Series
            {
                Name = item.GetProperty("n").GetString() ?? "",
                Values = item.GetProperty("v").EnumerateArray().Select(value => value.ValueKind == JsonValueKind.Number ? value.GetDouble() : 0).ToArray(),
                Color = item.TryGetProperty("c", out var color) ? Tone.Hex(color.GetString()) : null,
                Kind = item.TryGetProperty("k", out var kind) ? kind.GetString() : null,
            };
            if (item.TryGetProperty("grad", out var gradient))
            {
                series.Gradient = new Shape();
                series.Gradient.ReadGradient(gradient);
            }
            if (item.TryGetProperty("pg", out var gradients))
            {
                foreach (var point in gradients.EnumerateObject())
                {
                    if (!int.TryParse(point.Name, out var index)) continue;
                    var style = new Shape();
                    style.ReadGradient(point.Value);
                    series.PointGradients[index] = style;
                }
            }
            if (item.TryGetProperty("pc", out var points))
            {
                foreach (var point in points.EnumerateObject()) if (int.TryParse(point.Name, out var index)) series.PointColors[index] = Tone.Hex(point.Value.GetString());
            }
            if (item.TryGetProperty("spans", out var spans))
                foreach (var span in spans.EnumerateArray())
                    series.Spans.Add((span[0].GetDouble(), span[1].GetDouble()));
            if (item.TryGetProperty("segments", out var segments))
                foreach (var s in segments.EnumerateArray())
                    series.Segments.Add([s[0].GetDouble(), s[1].GetDouble(), s[2].GetDouble(), s[3].GetDouble()]);
            if (item.TryGetProperty("barWidth", out var barWidth))
            {
                series.BarWidth = barWidth.GetDouble();
                series.BarOffset = item.GetProperty("barOffset").GetDouble();
            }
            if (item.TryGetProperty("linePath", out var linePath))
                series.LinePath = linePath.EnumerateArray().Select(cmd => cmd.EnumerateArray().Select(n => n.GetDouble()).ToArray()).ToList();
            if (item.TryGetProperty("missing", out var missing))
                foreach (var index in missing.EnumerateArray()) series.Missing.Add(index.GetInt32());
            if (item.TryGetProperty("symbol", out var symbol))
            {
                series.Symbol = PointSymbol.Read(symbol);
                series.HideLine = item.TryGetProperty("hideLine", out var hideLine) && hideLine.GetBoolean();
                foreach (var entry in item.GetProperty("symbols").EnumerateObject())
                    if (int.TryParse(entry.Name, out var key)) series.Symbols[key] = PointSymbol.Read(entry.Value);
            }
            if (item.TryGetProperty("markers", out var markers))
            {
                foreach (var m in markers.EnumerateArray()) series.Markers.Add(new((int)m[0].GetDouble(), m[1].GetDouble(), m[2].GetDouble(), m[3].GetDouble()));
            }
            chart.AllSeries.Add(series);
        }
        return chart;
    }
}

public sealed class ShapeRun
{
    public string Text = "";
    public bool Bold, Italic, Underline, Strike;
    public string? Family;
    public double? Size;
    public Color? Color;
}

public sealed class ShapeParagraph
{
    public List<ShapeRun> Runs = new();
    public string? Align;
    public double Before, After;
    public double? LineMultiple;
}

/// A shape, text box or line as the document describes it.
public sealed class Shape
{
    public Picture? Media;
    public string Geometry = "rect", Text = "";
    public Color? Fill, Line, TextColor;
    public double FillAlpha = 1, LineAlpha = 1, LineWidth = 1, Rotation;
    public double[]? Dashes, Frame, Insets, GradientFocus;
    public bool RoundCaps, IsTextBox, FlipsHorizontally, FlipsVertically, GradientTurns = true, GradientScaled, ShadowTurns;
    public (string Kind, double Width, double Length)? Start, End;
    public double? FontSize, GradientAngle;
    public string? Direction, Anchor, PatternCells;
    public List<(double Position, Color Color)>? Stops;
    public Color PatternFore, PatternBack, ShadowColor, GlowColor;
    public double ShadowBlur, ShadowX, ShadowY, GlowRadius;
    public bool HasShadow, HasGlow;
    public double OutlineWidth, OutlineHeight;
    public List<(char Kind, double[] Values)>? Outline;
    public List<ShapeParagraph>? Paragraphs;
    public List<(double Width, double Height)>? PreviousBoxes;
    public int TextColumns = 1;
    public double ColumnGap;
    public bool RtlColumns;

    public float[]? Directions;
    public bool IsLine => Directions != null || Outline == null && Geometry is "line" or "straightConnector1";

    static Color? Hex(JsonElement e, string key, double alpha = 1)
    {
        if (!e.TryGetProperty(key, out var value) || value.GetString() is not { } text) return null;
        var color = Tone.Hex(text);
        return Windows.UI.Color.FromArgb((byte)Math.Round(Math.Clamp(alpha, 0, 1) * 255), color.R, color.G, color.B);
    }

    static double Number(JsonElement e, string key, double fallback = 0) => e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number ? value.GetDouble() : fallback;

    static double[]? Numbers(JsonElement e, string key) =>
        e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Array ? value.EnumerateArray().Select(item => item.GetDouble()).ToArray() : null;

    static bool Flag(JsonElement e, string key) => e.TryGetProperty(key, out var value) && value.ValueKind != JsonValueKind.False;

    static (string, double, double)? Head(JsonElement e, string key) =>
        e.TryGetProperty(key, out var head) ? (head.GetProperty("k").GetString() ?? "arrow", Number(head, "w", 3), Number(head, "l", 3)) : null;

    internal void ReadGradient(JsonElement gradient)
    {
        Stops = gradient.GetProperty("stops").EnumerateArray().Select(stop =>
        {
            var color = Tone.Hex(stop[1].GetString());
            return (stop[0].GetDouble(), Windows.UI.Color.FromArgb((byte)Math.Round(Math.Clamp(stop[2].GetDouble(), 0, 1) * 255), color.R, color.G, color.B));
        }).ToList();
        GradientTurns = Flag(gradient, "turns");
        if (Numbers(gradient, "lin") is { Length: 2 } linear)
        {
            GradientAngle = linear[0];
            GradientScaled = linear[1] != 0;
        }
        GradientFocus = Numbers(gradient, "path");
    }

    public static Shape Parse(JsonElement e)
    {
        var shape = new Shape
        {
            Media = e.TryGetProperty("media", out var media) ? Picture.Parse(media) : null,
            Geometry = e.TryGetProperty("g", out var geometry) ? geometry.GetString() ?? "rect" : "rect",
            Text = e.TryGetProperty("text", out var text) ? text.GetString() ?? "" : "",
            FillAlpha = Number(e, "fa", 1), LineAlpha = Number(e, "la", 1), LineWidth = Number(e, "lw", 1), Rotation = Number(e, "rot"),
            Dashes = Numbers(e, "dash"), Frame = Numbers(e, "frame"), Insets = Numbers(e, "ti"),
            RoundCaps = Flag(e, "caps"), IsTextBox = Flag(e, "tb"), FlipsHorizontally = Flag(e, "fh"), FlipsVertically = Flag(e, "fv"),
            Start = Head(e, "ls"), End = Head(e, "le"),
            FontSize = e.TryGetProperty("fs", out var size) ? size.GetDouble() : null,
            TextColumns = (int)Number(e, "textColumns", 1),
            ColumnGap = Number(e, "columnGap"),
            RtlColumns = e.TryGetProperty("rtlColumns", out var rtl) && rtl.GetBoolean(),
            Direction = e.TryGetProperty("td", out var direction) ? direction.GetString() : null,
            Anchor = e.TryGetProperty("ta", out var anchor) ? anchor.GetString() : null,
        };
        if (e.TryGetProperty("previousBoxes", out var boxes))
            shape.PreviousBoxes = boxes.EnumerateArray().Select(box => (box[0].GetDouble(), box[1].GetDouble())).ToList();
        shape.Fill = Hex(e, "fill", shape.FillAlpha);
        shape.Line = Hex(e, "line", shape.LineAlpha);
        shape.TextColor = Hex(e, "tc");
        if (e.TryGetProperty("grad", out var gradient)) shape.ReadGradient(gradient);
        if (e.TryGetProperty("pat", out var pattern))
        {
            shape.PatternCells = pattern.GetProperty("cells").GetString();
            shape.PatternFore = Hex(pattern, "fg") ?? default;
            shape.PatternBack = Hex(pattern, "bg") ?? default;
        }
        if (e.TryGetProperty("shadow", out var shadow))
        {
            shape.HasShadow = true;
            shape.ShadowBlur = Number(shadow, "b");
            shape.ShadowX = Number(shadow, "x");
            shape.ShadowY = Number(shadow, "y");
            shape.ShadowColor = Hex(shadow, "c", Number(shadow, "a", 1)) ?? default;
            shape.ShadowTurns = Flag(shadow, "t");
        }
        if (e.TryGetProperty("glow", out var glow))
        {
            shape.HasGlow = true;
            shape.GlowRadius = Number(glow, "r");
            shape.GlowColor = Hex(glow, "c", Number(glow, "a", 1)) ?? default;
        }
        if (e.TryGetProperty("directions", out var directions) && directions.GetArrayLength() == 4)
            shape.Directions = directions.EnumerateArray().Select(n => n.GetSingle()).ToArray();
        if (e.TryGetProperty("outline", out var outline))
        {
            shape.OutlineWidth = Number(outline, "w");
            shape.OutlineHeight = Number(outline, "h");
            shape.Outline = outline.GetProperty("e").EnumerateArray().Select(element =>
                ((element[0].GetString() ?? "Z")[0], element.EnumerateArray().Skip(1).Select(value => value.GetDouble()).ToArray())).ToList();
        }
        if (e.TryGetProperty("paras", out var paragraphs))
        {
            shape.Paragraphs = paragraphs.EnumerateArray().Select(paragraph => new ShapeParagraph
            {
                Align = paragraph.TryGetProperty("al", out var align) ? align.GetString() : null,
                Before = Number(paragraph, "sb"), After = Number(paragraph, "sa"),
                LineMultiple = paragraph.TryGetProperty("lh", out var multiple) ? multiple.GetDouble() : null,
                Runs = paragraph.GetProperty("runs").EnumerateArray().Select(run => new ShapeRun
                {
                    Text = run.GetProperty("t").GetString() ?? "",
                    Bold = Flag(run, "b"), Italic = Flag(run, "i"), Underline = Flag(run, "u"), Strike = Flag(run, "x"),
                    Family = run.TryGetProperty("f", out var family) ? family.GetString() : null,
                    Size = run.TryGetProperty("z", out var points) ? points.GetDouble() : null,
                    Color = Hex(run, "c"),
                }).ToList(),
            }).ToList();
        }
        return shape;
    }
}

public sealed record CombinedText(string Brackets, CombinedText.Piece[][] Rows, bool? RotatedCompression = null)
{
    public readonly record struct Piece(string Text, int Style);
    public readonly record struct Part(Piece Piece, float X, float Y, float Scale);

    public static CombinedText Parse(JsonElement run)
    {
        static Piece[] Read(JsonElement row) => row.EnumerateArray().Select(piece =>
            new Piece(piece.GetProperty("t").GetString() ?? "", piece.GetProperty("s").GetInt32())).ToArray();
        if (run.TryGetProperty("rotatedCompression", out var compress))
            return new("", [Read(run.GetProperty("pc"))], compress.GetBoolean());
        return new(run.GetProperty("brackets").GetString() ?? "", run.GetProperty("rows").EnumerateArray().Select(Read).ToArray());
    }

    internal (Part[] Parts, float Width, float Height, float Baseline, float RotationScale) Layout(int style, Func<Piece, float, (float Width, float Height, float Baseline)> measure)
    {
        var scale = RotatedCompression.HasValue ? 1 : 0.5f;
        var rows = Rows.Select(row => row.Select(piece => (Piece: piece, Size: measure(piece, scale))).ToArray()).ToArray();
        var width = rows.Max(row => row.Sum(p => p.Size.Width));
        var height = rows.Sum(row => row.Max(p => p.Size.Height));
        var left = new Piece(Brackets.Length == 2 ? Brackets[..1] : " ", style);
        var full = measure(left, 1);
        var leftWidth = Brackets.Length == 2 ? full.Width : 0;
        var total = Math.Max(height, full.Height);
        var parts = new List<Part>();
        var y = (total - height) / 2;
        foreach (var row in rows)
        {
            var x = leftWidth + (width - row.Sum(p => p.Size.Width)) / 2;
            var baseline = row.Max(p => p.Size.Baseline);
            foreach (var part in row)
            {
                parts.Add(new(part.Piece, x, y + baseline - part.Size.Baseline, scale));
                x += part.Size.Width;
            }
            y += row.Max(p => p.Size.Height);
        }
        if (RotatedCompression is bool compress)
        {
            var extent = compress ? Math.Min(width, total) : width;
            var baseline = Math.Clamp(full.Baseline + (extent - full.Height) / 2, 0, extent);
            return (parts.ToArray(), total, extent, baseline, extent / Math.Max(1, width));
        }
        var bracketY = (total - full.Height) / 2;
        width += leftWidth;
        if (Brackets.Length == 2)
        {
            parts.Add(new(left, 0, bracketY, 1));
            var right = new Piece(Brackets[1..], style);
            parts.Add(new(right, width, bracketY, 1));
            width += measure(right, 1).Width;
        }
        return (parts.ToArray(), width, total, bracketY + full.Baseline, 0);
    }
}

public sealed record Ruby(string Text, int Style, string Alignment, float Raise)
{
    public (float Width, float BaseX, float BaseY, float GuideX) Position(
        float bodyWidth, float bodyBaseline, float guideWidth, float guideBaseline, float guideHeight, float scale)
    {
        var width = Math.Max(bodyWidth, guideWidth);
        float Offset(float w) => Alignment switch { "left" => 0, "right" => width - w, _ => (width - w) / 2 };
        return (width, Offset(bodyWidth), Math.Max(guideHeight, Raise * scale + guideBaseline - bodyBaseline), Offset(guideWidth));
    }
}

public sealed class Run
{
    public int? Reference;
    public int[]? Markers;
    public int Style;
    public RunKind Kind;
    public string Text = "";
    public JsonObject? Patch;
    public string? Link, Revision, RevisionAuthor;
    /// A change this session made while changes were tracked, which the engine has yet to hear of.
    public string? Track;
    /// The link is one the engine has yet to hear of.
    public bool LinkChanged;
    public Picture? Picture;
    /// The token's text as the engine drew it, by which it knows it untouched.
    public string? TokenText, NoteGroup, NoteKey;
    public JsonElement? Equation;
    public Ruby? Guide;
    public CombinedText? Combined;
    /// Typed by the input method and not yet settled.
    public bool Composing;

    public int Length => Kind is RunKind.Text or RunKind.Token ? Text.Length : 1;

    public Run Clone() => new()
    {
        Reference = Reference, Markers = null, Style = Style, Kind = Kind, Text = Text, Patch = (JsonObject?)Patch?.DeepClone(),
        Link = Link, Revision = Revision, RevisionAuthor = RevisionAuthor, Track = Track, LinkChanged = LinkChanged, Picture = Picture,
        TokenText = TokenText, Equation = Equation, Guide = Guide, Combined = Combined, NoteGroup = NoteGroup, NoteKey = NoteKey,
    };

    public JsonObject Json()
    {
        var json = new JsonObject();
        if (Reference is { } reference) json["r"] = reference;
        if (Markers != null) json["m"] = new JsonArray(Markers.Select(marker => (JsonNode)marker).ToArray());
        if (Patch != null) json["p"] = Patch.DeepClone();
        if (Track != null) json["rv"] = Track;
        if (LinkChanged) json["href"] = Link ?? "";
        switch (Kind)
        {
            case RunKind.Text: json["t"] = Text; break;
            case RunKind.Tab: json["k"] = "tab"; break;
            case RunKind.Break: json["k"] = "br"; break;
            case RunKind.Page: json["k"] = "page"; break;
            case RunKind.Column: json["k"] = "col"; break;
            case RunKind.Image: json["k"] = "img"; break;
            case RunKind.Token:
                json["k"] = "tok";
                json["t"] = Text;
                json["same"] = true;
                break;
        }
        return json;
    }
}

public abstract class Block
{
    public string Id = "";
    public List<Block>? Container;
    public TableCell? Cell;
    public bool Dirty;

    public abstract JsonObject Json();

    /// What the engine reads back: the block's ID alone where nothing in it changed.
    public JsonObject EditJson() => Dirty ? Json() : new JsonObject { ["id"] = Id };

    public void Touch()
    {
        Dirty = true;
        for (var cell = Cell; cell != null; cell = cell.Table.Cell) cell.Table.Dirty = true;
    }
}

public sealed class ParagraphLook
{
    public List<(float Position, string Alignment)> Tabs = new();
    public bool RightToLeft, SpaceLatin, SpaceDigits;
    public string Align = "left";
    public double Left, Right, First, Before, After;
    public double? LineMultiple, LineExact, LineAtLeast;
    public bool ListItem;
    public string? LabelAlign, Suffix;
    public double TabInterval = 36;

    public IEnumerable<(int Start, int Length, int East)> ScriptGaps(string text, int from)
    {
        if (!SpaceLatin && !SpaceDigits) yield break;
        var previous = from;
        bool east = false, narrow = false;
        for (var at = from; at < text.Length;)
        {
            var size = System.Globalization.StringInfo.GetNextTextElementLength(text, at);
            if (!Rune.TryGetRuneAt(text, at, out var rune)) rune = Rune.ReplacementChar;
            var nextEast = Rune.IsLetter(rune) && rune.Value is >= 0x1100 and <= 0x11FF
                or >= 0x2E80 and <= 0x9FFF or >= 0xA960 and <= 0xA97F or >= 0xAC00 and <= 0xD7FF
                or >= 0xF900 and <= 0xFAFF or >= 0xFF61 and <= 0xFFEF or >= 0x1B000 and <= 0x1B16F or >= 0x20000 and <= 0x323AF;
            var nextNarrow = (SpaceDigits && rune.Value is >= '0' and <= '9') || (SpaceLatin && rune.Value < 0x250 && Rune.IsLetter(rune));
            if ((east && nextNarrow) || (narrow && nextEast)) yield return (previous, at - previous, east ? previous : at);
            previous = at;
            east = nextEast;
            narrow = nextNarrow;
            at += size;
        }
    }

    public (double LabelX, double FirstLineShift) LabelPlacement(double width, double space, double available)
    {
        var indent = RightToLeft ? Right : Left;
        var start = Math.Max(0, indent + First) - width * (LabelAlign switch { "right" => 1, "center" => 0.5, _ => 0 });
        var end = start + width;
        var text = end;
        if (Suffix == "space") text += space;
        if (Suffix == "tab")
        {
            text = indent;
            if (end > indent - 0.5)
            {
                text = (Math.Floor((end + 0.5) / TabInterval) + 1) * TabInterval;
                foreach (var stop in Tabs) if (stop.Position > end + 0.5) text = Math.Min(text, stop.Position);
            }
        }
        return (RightToLeft ? available - end : start, text - indent);
    }

    public Shading? Pattern;
    public Tone? Background;
    public Dictionary<char, BorderLine>? Borders;
    public string Raw = "";

    public static ParagraphLook Parse(JsonElement e)
    {
        var look = new ParagraphLook { Raw = e.GetRawText() };
        if (e.TryGetProperty("tabs", out var tabs))
            foreach (var stop in tabs.EnumerateArray())
                look.Tabs.Add((stop.GetProperty("p").GetSingle(), stop.GetProperty("a").GetString() ?? "left"));
        look.SpaceLatin = e.TryGetProperty("spaceLatin", out var latin) && latin.GetBoolean();
        look.SpaceDigits = e.TryGetProperty("spaceDigits", out var digits) && digits.GetBoolean();
        look.RightToLeft = e.TryGetProperty("rtl", out var rtl) && rtl.GetBoolean();
        if (e.TryGetProperty("a", out var a)) look.Align = a.GetString() ?? "left";
        look.Left = Number(e, "il");
        look.Right = Number(e, "ir");
        look.First = Number(e, "fi");
        if (e.TryGetProperty("labelAlign", out var alignment)) look.LabelAlign = alignment.GetString();
        if (e.TryGetProperty("suffix", out var suffix)) look.Suffix = suffix.GetString();
        if (e.TryGetProperty("tabInterval", out var interval)) look.TabInterval = Math.Max(1, interval.GetDouble());
        look.Before = Number(e, "sb");
        look.After = Number(e, "sa");
        if (e.TryGetProperty("lm", out var lm)) look.LineMultiple = lm.GetDouble();
        if (e.TryGetProperty("le", out var le)) look.LineExact = le.GetDouble();
        if (e.TryGetProperty("ll", out var ll)) look.LineAtLeast = ll.GetDouble();
        look.ListItem = e.TryGetProperty("li", out var li) && li.ValueKind == JsonValueKind.True;
        look.Background = Tone.Parse(e, "bg");
        look.Pattern = Shading.Parse(e);
        if (e.TryGetProperty("bd", out var borders))
        {
            look.Borders = new();
            foreach (var edge in borders.EnumerateObject())
            {
                look.Borders[edge.Name[0]] = BorderLine.Parse(edge.Value);
            }
        }
        return look;
    }

    static double Number(JsonElement e, string key) => e.TryGetProperty(key, out var value) ? value.GetDouble() : 0;
}

public sealed class Paragraph : Block
{
    /// The paragraph this one was split from, until the engine has been told of it.
    public string? Origin;
    public ParagraphLook Look = new();
    public string? Label;
    public int LabelStyle;
    public Picture? Bullet;
    public string? StyleId;
    public int Heading;
    public int? RenderedPage;
    public bool PageBreakBefore, KeepNext, KeepLines, WidowControl = true, SuppressLineNumbers, MirrorIndents;
    public string? SectionBreak;
    public List<Run> Runs = new();
    public int[]? Markers;
    /// The paragraph's mark, when it is a tracked change: who made it, and what the engine has yet to hear of it ("" for no longer one).
    public string? MarkRevision, MarkAuthor, MarkTrack;
    public ParagraphBox? Box;
    /// Colours over the text, for source code: start, length, colour.
    public List<(int Start, int Length, Color Color)>? Tints;

    public int Length => Runs.Sum(run => run.Length);
    public bool EndsInPageBreak => Runs.Count > 0 && Runs[^1].Kind == RunKind.Page;

    public string Text
    {
        get
        {
            var builder = new StringBuilder();
            foreach (var run in Runs) builder.Append(run.Kind switch
            {
                RunKind.Text or RunKind.Token => run.Text,
                RunKind.Tab => "\t",
                RunKind.Break => "\u2028",
                _ => "\uFFFC",
            });
            return builder.ToString();
        }
    }

    public void Changed()
    {
        RenderedPage = null;
        Box = null;
        Touch();
    }

    public override JsonObject Json()
    {
        var json = new JsonObject { ["k"] = "p", ["r"] = new JsonArray(Runs.Select(run => (JsonNode)run.Json()).ToArray()) };
        if (Origin != null)
        {
            json["id"] = Origin;
            json["nid"] = Id;
        }
        else
        {
            json["id"] = Id;
        }
        if (Markers != null) json["m"] = new JsonArray(Markers.Select(marker => (JsonNode)marker).ToArray());
        if (MarkTrack != null) json["mrv"] = MarkTrack;
        return json;
    }

    /// The run holding the unit at `offset`, and how far into it. At a boundary, the run before unless `after`.
    public (int Index, int Inside) Locate(int offset, bool after = false)
    {
        var start = 0;
        for (var index = 0; index < Runs.Count; index++)
        {
            var length = Runs[index].Length;
            if (offset < start + length || (!after && offset == start + length && length > 0) || index == Runs.Count - 1)
            {
                return (index, Math.Clamp(offset - start, 0, length));
            }
            start += length;
        }
        return (-1, 0);
    }

    /// Makes `offset` a boundary between runs, and returns the index of the run that starts there.
    public int SplitAt(int offset)
    {
        var start = 0;
        for (var index = 0; index < Runs.Count; index++)
        {
            var run = Runs[index];
            if (offset == start) return index;
            if (offset < start + run.Length)
            {
                // Only text divides; a field cut in two is text from then on.
                var inside = offset - start;
                var tail = run.Clone();
                tail.Kind = RunKind.Text;
                tail.Text = run.Text[inside..];
                run.Kind = RunKind.Text;
                run.Text = run.Text[..inside];
                Runs.Insert(index + 1, tail);
                return index + 1;
            }
            start += run.Length;
        }
        return Runs.Count;
    }

    public void Delete(int from, int to)
    {
        if (to <= from) return;
        var first = SplitAt(from);
        var last = SplitAt(to);
        // What shows nothing, such as a field's own code, isn't deleted by deleting what follows it.
        while (first < last && Runs[first].Length == 0) first++;
        var markers = Runs.Skip(first).Take(last - first).SelectMany(run => run.Markers ?? []).ToArray();
        var emptied = last > first && Runs.Count == last - first ? Runs[first].Clone() : null;
        Runs.RemoveRange(first, last - first);
        if (emptied != null) Runs.Add(Hollow(emptied));
        if (markers.Length > 0)
        {
            // What the removed text carried, such as a bookmark, stays where it was.
            if (first < Runs.Count) Runs[first].Markers = [.. markers, .. Runs[first].Markers ?? []];
            else Markers = [.. markers, .. Markers ?? []];
        }
        Changed();
    }

    /// A run with nothing in it, which keeps the look of the text that was there for what is typed next.
    public static Run Hollow(Run like)
    {
        var run = like.Clone();
        run.Kind = RunKind.Text;
        run.Text = "";
        run.Picture = null;
        run.Link = null;
        return run;
    }

    /// Puts text in at `offset`, in the look of the text it lands in, or of `typing` when given.
    public void Insert(int offset, string text, Run? typing = null, bool composing = false)
    {
        if (text.Length == 0) return;
        if (typing == null && !composing && Runs.Count > 0)
        {
            var (index, inside) = Locate(offset);
            var run = Runs[index];
            if (run.Kind == RunKind.Text && !run.Composing)
            {
                run.Text = run.Text.Insert(inside, text);
                Changed();
                return;
            }
        }
        var at = SplitAt(offset);
        var template = typing ?? (at > 0 ? Runs[at - 1] : at < Runs.Count ? Runs[at] : null);
        var inserted = template?.Clone() ?? new Run();
        inserted.Kind = RunKind.Text;
        inserted.Text = text;
        inserted.Picture = null;
        inserted.Composing = composing;
        Runs.Insert(at, inserted);
        Changed();
    }

    public void InsertRun(int offset, Run run)
    {
        Runs.Insert(SplitAt(offset), run);
        Changed();
    }

    /// The run whose look text typed at `offset` takes.
    public Run? RunAt(int offset)
    {
        if (Runs.Count == 0) return null;
        var (index, _) = Locate(offset);
        return Runs[index];
    }
}

public sealed class TableCell
{
    public bool FitText, NoWrap;
    public string Id = "";
    public Table Table = null!;
    public List<Block> Blocks = new();
    public float[] Padding = [1.5f, 5.4f, 1.5f, 5.4f];
    public string? Vertical, Direction;
    public Dictionary<char, BorderLine>? Edges;
    public int Span = 1, RowSpan = 1;
    public string? Merge;
    public Shading? Pattern;
    public Tone? Background;
}

public sealed class TableRow
{
    public string Id = "";
    public bool Header, CannotSplit;
    public int KeepRows = 1, KeepGroup = 1;
    public double? Height, ExactHeight;
    public float Spacing;
    public List<TableCell> Cells = new();
}

public sealed record TablePosition(string Horizontal, string Vertical, float X, float Y, string? XSpec, string? YSpec, float[] Gaps, bool Overlap, float Rotation = 0)
{
    public static TablePosition Parse(JsonElement value) => new(
        value.GetProperty("horizontal").GetString()!, value.GetProperty("vertical").GetString()!,
        value.GetProperty("x").GetSingle(), value.GetProperty("y").GetSingle(),
        value.TryGetProperty("xSpec", out var x) ? x.GetString() : null,
        value.TryGetProperty("ySpec", out var y) ? y.GetString() : null,
        value.GetProperty("gaps").EnumerateArray().Select(n => n.GetSingle()).ToArray(), value.GetProperty("overlap").GetBoolean(),
        value.TryGetProperty("rotation", out var rotation) ? rotation.GetSingle() : 0);

    public (float X, float Y) Origin(float pageX, float pageTop, float pageWidth, float pageHeight,
        float left, float top, float width, float bottom, float cursor, float tableWidth, float height, bool even)
    {
        float start = Horizontal == "page" ? pageX : left;
        float room = (Horizontal == "page" ? pageWidth : width) - tableWidth;
        float x = XSpec switch
        {
            "center" => room / 2, "right" => room, "left" => 0,
            "inside" => even ? room : 0, "outside" => even ? 0 : room, _ => X * ParagraphBox.PX,
        };
        float y = Vertical switch { "page" => pageTop, "margin" => top, _ => cursor };
        float space = (Vertical == "page" ? pageTop + pageHeight : bottom) - y - height;
        return (start + x, y + (YSpec switch { "center" => space / 2, "bottom" => space, "top" => 0, _ => Y * ParagraphBox.PX }));
    }
}

public sealed class Table : Block
{
    public TablePosition? Position;
    public double? PageX;
    public double[] Columns = [];
    public bool AutoFit;
    public bool RightToLeft;
    public float CellOffset(float width, float offset, float span) => RightToLeft ? width - offset - span : offset;
    public bool Borders;
    public Tone? BorderColor;
    public string? Align;
    public double Indent;
    public List<TableRow> Rows = new();

    public override JsonObject Json() => new()
    {
        ["k"] = "t", ["id"] = Id,
        ["rows"] = new JsonArray(Rows.Select(row => (JsonNode)new JsonObject
        {
            ["id"] = row.Id,
            ["c"] = new JsonArray(row.Cells.Select(cell => (JsonNode)new JsonObject
            {
                ["id"] = cell.Id,
                ["b"] = new JsonArray(cell.Blocks.Select(block => (JsonNode)block.EditJson()).ToArray()),
            }).ToArray()),
        }).ToArray()),
    };
}

public sealed class Preserved : Block
{
    public Paragraph Shown = new();
    public Table? ShownTable;

    public override JsonObject Json() => new() { ["k"] = "x", ["id"] = Id };
}

public sealed class Section
{
    public double Width = 612, Height = 792, Top = 72, Bottom = 72, Left = 72, Right = 72, HeaderDistance = 36, FooterDistance = 36;
    public string Start = "nextPage";
    public bool TitlePage, MirrorMargins, RightToLeft;
    public (float X, float Width)[] Columns = [];
    public string? TextDirection, VerticalAlignment, FootnotePosition, EndnotePosition;
    public string? NumberFormat;
    public int? NumberStart;
    public sealed record LineNumbers(long Start, long Step, float Distance, string Restart);
    public LineNumbers? Numbering;
    public sealed record Border(string Style, float Width, float Space, Tone Color);
    public Dictionary<string, Border> Borders = new();
    public bool FromPageEdge;
    public string? BorderDisplay;
    public sealed record StyleReference(string Token, string Style, bool Last);
    public sealed record Watermark(string Text, string Font, Color Ink, float Angle, float Width, float Height);
    public sealed record Margin(string Text, string Align, List<StyleReference> References, JsonElement Blocks, Watermark? Mark);
    public Dictionary<string, Margin> Headers = new(), Footers = new();

    public static Section Parse(JsonElement e)
    {
        var section = new Section
        {
            Width = e.GetProperty("w").GetDouble(), Height = e.GetProperty("h").GetDouble(),
            Top = e.GetProperty("mt").GetDouble(), Bottom = e.GetProperty("mb").GetDouble(),
            Left = e.GetProperty("ml").GetDouble(), Right = e.GetProperty("mr").GetDouble(),
            HeaderDistance = e.GetProperty("hd").GetDouble(), FooterDistance = e.GetProperty("fd").GetDouble(),
            FootnotePosition = e.TryGetProperty("footnotePosition", out var fp) ? fp.GetString() : null,
            EndnotePosition = e.TryGetProperty("endnotePosition", out var ep) ? ep.GetString() : null,
            Start = e.GetProperty("start").GetString() ?? "nextPage",
            TextDirection = e.TryGetProperty("td", out var direction) ? direction.GetString() : null,
            VerticalAlignment = e.TryGetProperty("va", out var alignment) ? alignment.GetString() : null,
            RightToLeft = e.TryGetProperty("rtl", out var rtl) && rtl.GetBoolean(),
            MirrorMargins = e.TryGetProperty("mirror", out var mirror) && mirror.GetBoolean(),
            TitlePage = e.TryGetProperty("title", out var title) && title.ValueKind == JsonValueKind.True,
        };
        if (e.TryGetProperty("columns", out var columns))
            section.Columns = columns.EnumerateArray().Select(c => (c.GetProperty("x").GetSingle(), c.GetProperty("w").GetSingle())).ToArray();
        if (e.TryGetProperty("ln", out var lines))
            section.Numbering = new(lines.GetProperty("start").GetInt64(), Math.Max(1, lines.GetProperty("by").GetInt64()),
                lines.GetProperty("distance").GetSingle(), lines.GetProperty("restart").GetString() ?? "newPage");
        if (e.TryGetProperty("pb", out var frame))
        {
            section.FromPageEdge = frame.GetProperty("fp").GetBoolean();
            section.BorderDisplay = frame.GetProperty("d").GetString();
            foreach (var edge in frame.GetProperty("s").EnumerateObject())
            {
                var line = edge.Value;
                section.Borders[edge.Name] = new(line.GetProperty("st").GetString()?.ToLowerInvariant() ?? "single",
                    line.GetProperty("w").GetSingle(), line.GetProperty("sp").GetSingle(), Tone.Parse(line, "c") ?? default);
            }
        }
        if (e.TryGetProperty("nf", out var format)) section.NumberFormat = format.GetString();
        if (e.TryGetProperty("ns", out var start)) section.NumberStart = start.GetInt32();
        foreach (var (key, into) in new[] { ("head", section.Headers), ("foot", section.Footers) })
        {
            if (!e.TryGetProperty(key, out var parts) || parts.ValueKind != JsonValueKind.Object) continue;
            foreach (var part in parts.EnumerateObject())
            {
                var references = new List<StyleReference>();
                if (part.Value.TryGetProperty("refs", out var refs))
                {
                    foreach (var entry in refs.EnumerateArray())
                        references.Add(new(entry.GetProperty("token").GetString() ?? "", entry.GetProperty("style").GetString() ?? "",
                            entry.GetProperty("last").GetBoolean()));
                }
                Watermark? mark = null;
                if (part.Value.TryGetProperty("watermark", out var wm))
                {
                    var ink = Tone.Hex(wm.GetProperty("color").GetString());
                    ink.A = (byte)(255 * Math.Clamp(wm.GetProperty("opacity").GetSingle(), 0, 1));
                    mark = new(wm.GetProperty("text").GetString() ?? "", wm.GetProperty("font").GetString() ?? "",
                        ink, wm.GetProperty("rot").GetSingle(), wm.GetProperty("w").GetSingle(), wm.GetProperty("h").GetSingle());
                }
                var blocks = part.Value.TryGetProperty("blocks", out var content) ? content.Clone() : default;
                into[part.Name] = new Margin(part.Value.GetProperty("t").GetString() ?? "", part.Value.GetProperty("a").GetString() ?? "left", references, blocks, mark);
            }
        }
        return section;
    }
}

/// The document as the engine last drew it, with what has been typed since.
public sealed class DocModel
{
    internal bool IsMargin;
    public List<Block> Blocks = new();
    public List<RunLook> Looks = new();
    public Dictionary<string, string> Notes = new();
    public Dictionary<string, (bool Rule, string Text)> NoteSeparators = new();
    public Dictionary<string, string[]> NoteSeries = new();
    public List<Section> Sections = new();
    public bool EvenAndOdd;
    public ParagraphLook DefaultParagraph = new();
    public int DefaultRun;
    /// Plain text or source code: one paragraph a line, no pages.
    public bool IsCode;
    readonly Dictionary<string, int> lookIndex = new();

    public static DocModel Parse(JsonElement e)
    {
        var doc = new DocModel();
        if (e.TryGetProperty("notes", out var notes))
            foreach (var note in notes.EnumerateObject()) doc.Notes[note.Name] = note.Value.GetString() ?? "";
        if (e.TryGetProperty("noteSeparators", out var separators))
            foreach (var item in separators.EnumerateObject())
                doc.NoteSeparators[item.Name] = (item.Value.GetProperty("rule").GetBoolean(), item.Value.GetProperty("text").GetString() ?? "");
        if (e.TryGetProperty("noteSeries", out var series))
            foreach (var group in series.EnumerateObject())
                doc.NoteSeries[group.Name] = group.Value.EnumerateArray().Select(label => label.GetString() ?? "").ToArray();
        foreach (var look in e.GetProperty("runStyles").EnumerateArray()) doc.Looks.Add(RunLook.Parse(look));
        foreach (var section in e.GetProperty("sections").EnumerateArray()) doc.Sections.Add(Section.Parse(section));
        doc.EvenAndOdd = e.TryGetProperty("evenAndOdd", out var even) && even.ValueKind == JsonValueKind.True;
        if (e.TryGetProperty("defaults", out var defaults))
        {
            doc.DefaultParagraph = ParagraphLook.Parse(defaults.GetProperty("s"));
            doc.DefaultRun = defaults.GetProperty("r").GetInt32();
        }
        foreach (var block in e.GetProperty("blocks").EnumerateArray()) doc.Blocks.Add(doc.ParseBlock(block, doc.Blocks, null));
        if (doc.Blocks.Count == 0) doc.Blocks.Add(new Paragraph { Id = Guid.NewGuid().ToString().ToUpperInvariant(), Container = doc.Blocks });
        return doc;
    }

    public DocModel MarginContent(Section.Margin part, double width, double height, Func<string, string> resolve)
    {
        var model = new DocModel { IsMargin = true, Looks = Looks, DefaultParagraph = DefaultParagraph, DefaultRun = DefaultRun };
        model.Sections.Add(new Section { Width = width, Height = height, Top = 0, Bottom = 0, Left = 0, Right = 0 });
        if (part.Blocks.ValueKind == JsonValueKind.Array)
            foreach (var block in part.Blocks.EnumerateArray()) model.Blocks.Add(model.ParseBlock(block, model.Blocks, null));
        foreach (var run in model.Flatten().SelectMany(p => p.Runs))
        {
            run.Text = resolve(run.Text);
            if (run.TokenText != null) run.TokenText = run.Text;
        }
        return model;
    }

    Block ParseBlock(JsonElement e, List<Block> container, TableCell? cell)
    {
        var id = e.GetProperty("id").GetString() ?? "";
        switch (e.GetProperty("k").GetString())
        {
            case "t":
                var table = new Table { Id = id, Container = container, Cell = cell };
                if (e.TryGetProperty("position", out var position)) table.Position = TablePosition.Parse(position);
                if (e.TryGetProperty("pageX", out var pageX)) table.PageX = pageX.GetDouble();
                table.Columns = e.GetProperty("w").EnumerateArray().Select(width => width.GetDouble()).ToArray();
                table.Borders = e.GetProperty("b").GetBoolean();
                table.RightToLeft = e.TryGetProperty("rtl", out var rtlTable) && rtlTable.GetBoolean();
                table.AutoFit = e.TryGetProperty("autoFit", out var automatic) && automatic.GetBoolean();
                table.BorderColor = Tone.Parse(e, "bc");
                if (e.TryGetProperty("a", out var align)) table.Align = align.GetString();
                if (e.TryGetProperty("in", out var indent)) table.Indent = indent.GetDouble();
                foreach (var rowJson in e.GetProperty("rows").EnumerateArray())
                {
                    var row = new TableRow { Id = rowJson.GetProperty("id").GetString() ?? "" };
                    if (rowJson.TryGetProperty("gap", out var gap)) row.Spacing = gap.GetSingle();
                    if (rowJson.TryGetProperty("keepRows", out var keepRows)) row.KeepRows = keepRows.GetInt32();
                    if (rowJson.TryGetProperty("keepGroup", out var keepGroup)) row.KeepGroup = keepGroup.GetInt32();
                    row.CannotSplit = rowJson.TryGetProperty("cantSplit", out _);
                    row.Header = rowJson.TryGetProperty("hd", out _);
                    if (rowJson.TryGetProperty("h", out var height)) row.Height = height.GetDouble();
                    if (rowJson.TryGetProperty("hx", out var exact)) row.ExactHeight = exact.GetDouble();
                    foreach (var cellJson in rowJson.GetProperty("c").EnumerateArray())
                    {
                        var tableCell = new TableCell { Id = cellJson.GetProperty("id").GetString() ?? "", Table = table };
                        if (cellJson.TryGetProperty("rowSpan", out var verticalSpan)) tableCell.RowSpan = verticalSpan.GetInt32();
                        if (cellJson.TryGetProperty("span", out var span)) tableCell.Span = span.GetInt32();
                        if (cellJson.TryGetProperty("vm", out var merge)) tableCell.Merge = merge.GetString();
                        tableCell.Background = Tone.Parse(cellJson, "bg");
                        tableCell.Pattern = Shading.Parse(cellJson);
                        tableCell.FitText = cellJson.TryGetProperty("fit", out var fit) && fit.GetBoolean();
                        tableCell.NoWrap = cellJson.TryGetProperty("nowrap", out var nowrap) && nowrap.GetBoolean();
                        if (cellJson.TryGetProperty("pad", out var padding))
                            tableCell.Padding = padding.EnumerateArray().Select(value => value.GetSingle()).ToArray();
                        if (cellJson.TryGetProperty("dir", out var direction)) tableCell.Direction = direction.GetString();
                        if (cellJson.TryGetProperty("va", out var vertical)) tableCell.Vertical = vertical.GetString();
                        if (cellJson.TryGetProperty("bd", out var edges))
                        {
                            tableCell.Edges = new();
                            foreach (var edge in edges.EnumerateObject())
                            {
                                var side = edge.Name[0];
                                var line = BorderLine.Parse(edge.Value);
                                tableCell.Edges[side] = line;
                                var index = "trbl".IndexOf(side);
                                if (row.Spacing > 0 && index >= 0) tableCell.Padding[index] += line.Width;
                            }
                        }
                        foreach (var inner in cellJson.GetProperty("b").EnumerateArray())
                        {
                            tableCell.Blocks.Add(ParseBlock(inner, tableCell.Blocks, tableCell));
                        }
                        row.Cells.Add(tableCell);
                    }
                    table.Rows.Add(row);
                }
                return table;
            case "x":
                var preserved = new Preserved { Id = id, Container = container, Cell = cell };
                if (e.TryGetProperty("table", out var grid))
                {
                    preserved.ShownTable = (Table)ParseBlock(grid, container, cell);
                    return preserved;
                }
                preserved.Shown.Runs.Add(e.TryGetProperty("picture", out var image)
                    ? new Run { Kind = RunKind.Image, Picture = Picture.Parse(image), Style = DefaultRun }
                    : new Run { Text = e.GetProperty("t").GetString() ?? "", Style = DefaultRun });
                preserved.Shown.Look = DefaultParagraph;
                return preserved;
            default:
                return ParseParagraph(e, id, container, cell);
        }
    }

    Paragraph ParseParagraph(JsonElement e, string id, List<Block> container, TableCell? cell)
    {
        var paragraph = new Paragraph { Id = id, Container = container, Cell = cell };
        paragraph.Look = ParagraphLook.Parse(e.GetProperty("s"));
        if (e.TryGetProperty("l", out var label)) paragraph.Label = label.GetString();
        if (e.TryGetProperty("bullet", out var bullet)) paragraph.Bullet = Picture.Parse(bullet);
        if (e.TryGetProperty("ls", out var labelStyle)) paragraph.LabelStyle = labelStyle.GetInt32();
        if (e.TryGetProperty("st", out var style)) paragraph.StyleId = style.GetString();
        if (e.TryGetProperty("h", out var heading)) paragraph.Heading = heading.GetInt32();
        paragraph.MirrorIndents = e.TryGetProperty("mi", out _);
        paragraph.SuppressLineNumbers = e.TryGetProperty("sln", out _);
        paragraph.PageBreakBefore = e.TryGetProperty("pb", out _);
        if (e.TryGetProperty("renderedPage", out var renderedPage)) paragraph.RenderedPage = renderedPage.GetInt32();
        paragraph.KeepNext = e.TryGetProperty("kn", out _);
        paragraph.KeepLines = e.TryGetProperty("kl", out _);
        paragraph.WidowControl = !e.TryGetProperty("wc", out var widow) || widow.GetBoolean();
        if (e.TryGetProperty("sb", out var section)) paragraph.SectionBreak = section.GetString();
        if (e.TryGetProperty("rev", out var mark))
        {
            paragraph.MarkRevision = mark.GetProperty("k").GetString();
            paragraph.MarkAuthor = mark.TryGetProperty("a", out var who) ? who.GetString() : null;
        }
        if (e.TryGetProperty("m", out var trailing)) paragraph.Markers = trailing.EnumerateArray().Select(marker => marker.GetInt32()).ToArray();
        foreach (var r in e.GetProperty("r").EnumerateArray())
        {
            var run = new Run { Reference = r.GetProperty("r").GetInt32(), Style = r.GetProperty("s").GetInt32() };
            if (r.TryGetProperty("m", out var markers)) run.Markers = markers.EnumerateArray().Select(marker => marker.GetInt32()).ToArray();
            if (r.TryGetProperty("t", out var text)) run.Text = text.GetString() ?? "";
            if (r.TryGetProperty("href", out var link)) run.Link = link.GetString();
            if (r.TryGetProperty("rev", out var revision))
            {
                run.Revision = revision.GetProperty("k").GetString();
                run.RevisionAuthor = revision.TryGetProperty("a", out var author) ? author.GetString() : null;
            }
            run.Kind = (r.TryGetProperty("k", out var kind) ? kind.GetString() : null) switch
            {
                "tab" => RunKind.Tab, "br" => RunKind.Break, "page" => RunKind.Page, "col" => RunKind.Column,
                "img" => RunKind.Image, "tok" => RunKind.Token, _ => RunKind.Text,
            };
            if (run.Kind == RunKind.Token)
            {
                run.TokenText = run.Text;
                if (r.TryGetProperty("math", out var math)) run.Equation = math.Clone();
                if (r.TryGetProperty("rows", out _) || r.TryGetProperty("rotatedCompression", out _)) run.Combined = CombinedText.Parse(r);
                if (r.TryGetProperty("ruby", out var ruby))
                    run.Guide = new Ruby(ruby.GetProperty("t").GetString() ?? "", ruby.GetProperty("s").GetInt32(),
                        ruby.GetProperty("align").GetString() ?? "center", ruby.TryGetProperty("raise", out var raise) ? raise.GetSingle() : 0);
                if (r.TryGetProperty("noteKey", out var key)) run.NoteKey = key.GetString();
                if (r.TryGetProperty("group", out var group)) run.NoteGroup = group.GetString();
            }
            if (run.Kind == RunKind.Image)
            {
                run.Picture = Picture.Parse(r);
            }
            paragraph.Runs.Add(run);
        }
        return paragraph;
    }

    /// The index of a look like `look`, adding it if the document has none.
    public int LookIndex(RunLook look)
    {
        if (lookIndex.Count == 0) for (var index = 0; index < Looks.Count; index++) lookIndex.TryAdd(Looks[index].Key, index);
        if (lookIndex.TryGetValue(look.Key, out var found)) return found;
        Looks.Add(look);
        lookIndex[look.Key] = Looks.Count - 1;
        return Looks.Count - 1;
    }

    /// Every paragraph that can be typed in, in reading order.
    public List<Paragraph> Flatten()
    {
        var result = new List<Paragraph>();
        void Visit(List<Block> blocks)
        {
            foreach (var block in blocks)
            {
                if (block is Paragraph paragraph) result.Add(paragraph);
                else if (block is Table table) foreach (var row in table.Rows) foreach (var cell in row.Cells) Visit(cell.Blocks);
            }
        }
        Visit(Blocks);
        return result;
    }

    /// What changed since the engine last heard, as its `edit` command reads it.
    public JsonArray EditBlocks()
    {
        var blocks = new JsonArray(Blocks.Select(block => (JsonNode)block.EditJson()).ToArray());
        void Settle(List<Block> list)
        {
            foreach (var block in list)
            {
                block.Dirty = false;
                if (block is Paragraph paragraph) paragraph.Origin = null;
                else if (block is Table table) foreach (var row in table.Rows) foreach (var cell in row.Cells) Settle(cell.Blocks);
            }
        }
        Settle(Blocks);
        return blocks;
    }
}

public static class Fonts
{
    static HashSet<string>? installed;
    static readonly Dictionary<string, string?> resolved = new();

    static readonly Dictionary<string, string[]> Substitutes = new(StringComparer.OrdinalIgnoreCase)
    {
        ["Helvetica"] = ["Arial"], ["Helvetica Neue"] = ["Arial"], ["Times"] = ["Times New Roman"], ["Courier"] = ["Courier New"],
        ["Menlo"] = ["Consolas"], ["Monaco"] = ["Consolas"], ["SF Mono"] = ["Consolas"], ["Palatino"] = ["Palatino Linotype"],
        ["Hiragino Sans"] = ["Yu Gothic"], ["Hiragino Kaku Gothic ProN"] = ["Yu Gothic"], ["Hiragino Mincho ProN"] = ["Yu Mincho"],
        ["PingFang SC"] = ["Microsoft YaHei"], ["PingFang TC"] = ["Microsoft JhengHei"], ["Apple SD Gothic Neo"] = ["Malgun Gothic"],
        ["Carlito"] = ["Calibri"], ["Caladea"] = ["Cambria"], ["Liberation Serif"] = ["Times New Roman"],
        ["Liberation Sans"] = ["Arial"], ["Liberation Mono"] = ["Courier New"],
        ["serif"] = ["Times New Roman"], ["monospace"] = ["Consolas"], ["sans-serif"] = ["Segoe UI"], ["system-ui"] = ["Segoe UI"],
    };

    public static IEnumerable<string> Installed
    {
        get
        {
            Load();
            return installed!.OrderBy(name => name, StringComparer.CurrentCultureIgnoreCase);
        }
    }

    static void Load()
    {
        if (installed != null) return;
        installed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            foreach (var name in Microsoft.Graphics.Canvas.Text.CanvasTextFormat.GetSystemFontFamilies()) installed.Add(name);
        }
        catch
        {
        }
    }

    /// The first installed family in a CSS font stack, or what stands in for it here.
    public static string? Resolve(string? stack)
    {
        if (string.IsNullOrEmpty(stack)) return null;
        if (resolved.TryGetValue(stack, out var known)) return known;
        Load();
        string? result = null;
        foreach (var part in stack.Split(','))
        {
            var name = part.Trim().Trim('"');
            if (name.Length == 0) continue;
            if (installed!.Contains(name)) { result = name; break; }
            if (Substitutes.TryGetValue(name, out var stand) && stand.FirstOrDefault(installed.Contains) is { } substitute) { result = substitute; break; }
        }
        resolved[stack] = result;
        return result;
    }
}
