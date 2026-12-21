using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Brushes;
using Microsoft.Graphics.Canvas.Effects;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;
using Windows.UI;
using Windows.UI.Text;

namespace Libretto.Pages;

/// Draws shapes, text boxes and lines as the Mac draws them. Everything here is in points.
static class ShapePainter
{
    public readonly record struct Overhang(float Top, float Left, float Bottom, float Right)
    {
        public Rect Around(Rect frame) => new(frame.X - Left, frame.Y - Top, frame.Width + Left + Right, frame.Height + Top + Bottom);
    }

    /// How far a picture's shapes are drawn past its frame: a turned shape's corners, and with `effects`, shadows, glows and line ends.
    public static Overhang Past(Picture picture, bool effects)
    {
        if (picture.Shapes == null || picture.IsDiagram) return default;
        var bounds = new Rect(0, 0, picture.Width, picture.Height);
        var drawn = bounds;
        foreach (var (shape, rect) in Frames(picture, bounds)) drawn = Union(drawn, DrawnBounds(shape, rect, effects));
        static float Step(double value) => value > 0.01 ? (float)Math.Ceiling(value * 4) / 4 : 0;
        return new Overhang(Step(bounds.Y - drawn.Y), Step(bounds.X - drawn.X), Step(drawn.Bottom - bounds.Bottom), Step(drawn.Right - bounds.Right));
    }

    static IEnumerable<(Shape Shape, Rect Rect)> Frames(Picture picture, Rect bounds)
    {
        if (picture.Shapes == null) yield break;
        if (picture.GroupWidth > 0 || picture.GroupHeight > 0)
        {
            var scaleX = bounds.Width / Math.Max(picture.GroupWidth, 0.01);
            var scaleY = bounds.Height / Math.Max(picture.GroupHeight, 0.01);
            foreach (var shape in picture.Shapes)
            {
                if (shape.Frame is not { Length: 4 } frame) continue;
                yield return (shape, new Rect(bounds.X + frame[0] * scaleX, bounds.Y + frame[1] * scaleY, frame[2] * scaleX, frame[3] * scaleY));
            }
        }
        else if (picture.Shapes.Count > 0)
        {
            yield return (picture.Shapes[0], bounds);
        }
    }

    static Rect Union(Rect a, Rect b)
    {
        var left = Math.Min(a.X, b.X);
        var top = Math.Min(a.Y, b.Y);
        return new Rect(left, top, Math.Max(a.Right, b.Right) - left, Math.Max(a.Bottom, b.Bottom) - top);
    }

    static Rect Grown(Rect rect, double by) => new(rect.X - by, rect.Y - by, rect.Width + by * 2, rect.Height + by * 2);

    static Rect Inset(Rect rect, double dx, double dy) => new(rect.X + dx, rect.Y + dy, Math.Max(0, rect.Width - dx * 2), Math.Max(0, rect.Height - dy * 2));

    static Rect Applying(Rect rect, Matrix3x2 matrix)
    {
        var corners = new[]
        {
            Vector2.Transform(new Vector2((float)rect.X, (float)rect.Y), matrix), Vector2.Transform(new Vector2((float)rect.Right, (float)rect.Y), matrix),
            Vector2.Transform(new Vector2((float)rect.X, (float)rect.Bottom), matrix), Vector2.Transform(new Vector2((float)rect.Right, (float)rect.Bottom), matrix),
        };
        var left = corners.Min(corner => corner.X);
        var top = corners.Min(corner => corner.Y);
        return new Rect(left, top, corners.Max(corner => corner.X) - left, corners.Max(corner => corner.Y) - top);
    }

    static Vector2 Middle(Rect rect) => new((float)(rect.X + rect.Width / 2), (float)(rect.Y + rect.Height / 2));

    static Matrix3x2 Turn(Shape shape, Rect rect) =>
        shape.Rotation % 360 == 0 ? Matrix3x2.Identity : Matrix3x2.CreateRotation((float)(shape.Rotation * Math.PI / 180), Middle(rect));

    static Matrix3x2 Mirror(Shape shape, Rect rect) => !shape.FlipsHorizontally && !shape.FlipsVertically ? Matrix3x2.Identity
        : Matrix3x2.CreateScale(shape.FlipsHorizontally ? -1 : 1, shape.FlipsVertically ? -1 : 1, Middle(rect));

    static Vector2 ShadowOffset(Shape shape)
    {
        var offset = new Vector2((float)shape.ShadowX, (float)shape.ShadowY);
        return shape.ShadowTurns ? Vector2.TransformNormal(offset, Matrix3x2.CreateRotation((float)(shape.Rotation * Math.PI / 180))) : offset;
    }

    static Rect DrawnBounds(Shape shape, Rect rect, bool effects)
    {
        var turned = Applying(rect, Turn(shape, rect));
        if (!effects) return turned;
        var drawn = turned;
        if (shape.HasShadow)
        {
            var offset = ShadowOffset(shape);
            drawn = Union(drawn, Grown(new Rect(turned.X + offset.X, turned.Y + offset.Y, turned.Width, turned.Height), shape.ShadowBlur));
        }
        if (shape.HasGlow) drawn = Union(drawn, Grown(turned, shape.GlowRadius));
        if (shape.Line != null && shape.IsLine && (shape.Start != null || shape.End != null))
        {
            var reach = new[] { shape.Start, shape.End }.Where(head => head != null).Max(head => Math.Max(head!.Value.Width, head.Value.Length))
                * Math.Max(0.5, shape.LineWidth) / 2 + shape.LineWidth;
            drawn = Union(drawn, Grown(turned, reach));
        }
        return drawn;
    }

    /// Draws a picture's shapes in a frame given in the session's own units.
    public static void Draw(CanvasDrawingSession session, Picture picture, Rect frame, bool dark, Action<CanvasDrawingSession, Picture, Rect> drawPicture)
    {
        if (picture.Shapes == null || picture.Width <= 0) return;
        var before = session.Transform;
        var bounds = new Rect(0, 0, picture.Width, Math.Max(picture.Height, 0));
        var scaleY = picture.Height > 0.01 ? frame.Height / picture.Height : frame.Width / picture.Width;
        session.Transform = Matrix3x2.CreateScale((float)(frame.Width / picture.Width), (float)scaleY) * Matrix3x2.CreateTranslation((float)frame.X, (float)frame.Y) * before;
        try
        {
            if (picture.IsDiagram)
            {
                var frames = picture.Shapes.Where(shape => shape.Frame is { Length: 4 }).ToList();
                if (frames.Count == 0) return;
                var width = frames.Max(shape => shape.Frame![0] + shape.Frame[2]);
                var height = frames.Max(shape => shape.Frame![1] + shape.Frame[3]);
                var reach = frames.Where(shape => shape.IsLine).Select(shape =>
                    Math.Max(Math.Max(shape.Start?.Width ?? 0, shape.Start?.Length ?? 0),
                             Math.Max(shape.End?.Width ?? 0, shape.End?.Length ?? 0)) * shape.LineWidth / 2).DefaultIfEmpty().Max();
                var padding = Math.Min(reach, Math.Min(bounds.Width, bounds.Height) / 4);
                var scale = Math.Min((bounds.Width - 2 * padding) / Math.Max(width, 1), (bounds.Height - 2 * padding) / Math.Max(height, 1));
                foreach (var shape in frames)
                {
                    var rect = new Rect(padding + shape.Frame![0] * scale, padding + shape.Frame[1] * scale,
                                        shape.Frame[2] * scale, shape.Frame[3] * scale);
                    if (shape.IsLine) rect = Grown(rect, shape.LineWidth / 2 + 0.5);
                    DrawShape(session, shape, rect, dark, scale);
                }
                return;
            }
            foreach (var (shape, rect) in Frames(picture, bounds))
            {
                if (shape.Media is not Picture member)
                {
                    DrawShape(session, shape, rect, dark, 1);
                    continue;
                }
                var saved = session.Transform;
                session.Transform = Mirror(shape, rect) * Turn(shape, rect) * saved;
                drawPicture(session, member, rect);
                session.Transform = saved;
            }
        }
        finally
        {
            session.Transform = before;
        }
    }

    static Rect OutlineRect(Shape shape, Rect rect)
    {
        var margin = shape.LineWidth / 2 + 0.5;
        return Inset(rect, Math.Min(margin, rect.Width / 2), Math.Min(margin, rect.Height / 2));
    }

    static void DrawShape(CanvasDrawingSession session, Shape shape, Rect rect, bool dark, double textScale)
    {
        var saved = session.Transform;
        var turn = Turn(shape, rect);
        var mirrored = Mirror(shape, rect) * turn * saved;
        using var path = OutlinePath(session, shape, rect);
        if (shape.HasGlow && shape.GlowRadius > 0)
        {
            using var list = new CanvasCommandList(session);
            using (var drawing = list.CreateDrawingSession())
            {
                drawing.FillGeometry(path, shape.GlowColor);
                drawing.DrawGeometry(path, shape.GlowColor, (float)shape.GlowRadius);
            }
            using var blur = new GaussianBlurEffect { Source = list, BlurAmount = (float)shape.GlowRadius / 2.5f };
            session.Transform = mirrored;
            session.DrawImage(blur);
        }
        if (shape.HasShadow)
        {
            using var list = new CanvasCommandList(session);
            using (var drawing = list.CreateDrawingSession())
            {
                if (shape.Fill != null || shape.Stops != null || shape.PatternCells != null) drawing.FillGeometry(path, shape.ShadowColor);
                if (shape.Line != null) drawing.DrawGeometry(path, shape.ShadowColor, (float)Math.Max(0.5, shape.LineWidth));
            }
            using var blur = new GaussianBlurEffect { Source = list, BlurAmount = (float)shape.ShadowBlur / 2 };
            var offset = new Vector2((float)shape.ShadowX, (float)shape.ShadowY);
            if (shape.ShadowTurns)
            {
                session.Transform = mirrored;
                session.DrawImage(blur, offset);
            }
            else
            {
                session.Transform = mirrored * Matrix3x2.CreateTranslation(Vector2.TransformNormal(offset, saved));
                session.DrawImage(blur);
            }
        }
        session.Transform = mirrored;
        DrawOutline(session, shape, rect, path, turn);
        if (shape.Text.Length > 0)
        {
            session.Transform = (shape.FlipsVertically ? Matrix3x2.CreateRotation(MathF.PI, Middle(rect)) : Matrix3x2.Identity) * turn * saved;
            DrawText(session, shape, rect, dark, textScale);
        }
        session.Transform = saved;
    }

    static CanvasGeometry OutlinePath(ICanvasResourceCreator device, Shape shape, Rect rect)
    {
        return FramePath(device, shape, OutlineRect(shape, rect));
    }

    internal static CanvasGeometry FramePath(ICanvasResourceCreator device, Shape shape, Rect rect)
    {
        return shape.Outline != null ? OwnPath(device, shape, rect) : PresetPath(device, shape.Geometry, rect);
    }

    static CanvasGeometry OwnPath(ICanvasResourceCreator device, Shape shape, Rect rect)
    {
        var scaleX = shape.OutlineWidth > 0 ? rect.Width / shape.OutlineWidth : 1;
        var scaleY = shape.OutlineHeight > 0 ? rect.Height / shape.OutlineHeight : 1;
        Vector2 Point(double[] values, int at) => new((float)(rect.X + values[at] * scaleX), (float)(rect.Y + values[at + 1] * scaleY));
        using var builder = new CanvasPathBuilder(device);
        var open = false;
        foreach (var (kind, values) in shape.Outline!)
        {
            switch (kind)
            {
                case 'M' when values.Length >= 2:
                    if (open) builder.EndFigure(CanvasFigureLoop.Open);
                    builder.BeginFigure(Point(values, 0));
                    open = true;
                    break;
                case 'L' when open && values.Length >= 2: builder.AddLine(Point(values, 0)); break;
                case 'Q' when open && values.Length >= 4: builder.AddQuadraticBezier(Point(values, 2), Point(values, 0)); break;
                case 'C' when open && values.Length >= 6: builder.AddCubicBezier(Point(values, 2), Point(values, 4), Point(values, 0)); break;
                case 'Z' when open:
                    builder.EndFigure(CanvasFigureLoop.Closed);
                    open = false;
                    break;
            }
        }
        if (open) builder.EndFigure(CanvasFigureLoop.Open);
        return CanvasGeometry.CreatePath(builder);
    }

    static CanvasGeometry PresetPath(ICanvasResourceCreator device, string geometry, Rect rect)
    {
        float x = (float)rect.X, y = (float)rect.Y, w = (float)rect.Width, h = (float)rect.Height;
        CanvasGeometry Polygon(params (double X, double Y)[] points) =>
            CanvasGeometry.CreatePolygon(device, points.Select(point => new Vector2(x + w * (float)point.X, y + h * (float)point.Y)).ToArray());
        switch (geometry)
        {
            case "roundRect" or "flowChartAlternateProcess" or "wedgeRoundRectCallout":
                var radius = Math.Min(w, h) * 0.16f;
                return CanvasGeometry.CreateRoundedRectangle(device, x, y, w, h, radius, radius);
            case "ellipse" or "flowChartConnector" or "donut" or "cloud" or "wedgeEllipseCallout":
                return CanvasGeometry.CreateEllipse(device, x + w / 2, y + h / 2, w / 2, h / 2);
            case "triangle" or "flowChartExtract": return Polygon((0.5, 0), (1, 1), (0, 1));
            case "rtTriangle": return Polygon((0, 0), (1, 1), (0, 1));
            case "diamond" or "flowChartDecision": return Polygon((0.5, 0), (1, 0.5), (0.5, 1), (0, 0.5));
            case "parallelogram" or "flowChartInputOutput": return Polygon((0.25, 0), (1, 0), (0.75, 1), (0, 1));
            case "trapezoid": return Polygon((0.2, 0), (0.8, 0), (1, 1), (0, 1));
            case "homePlate": return Polygon((0, 0), (0.8, 0), (1, 0.5), (0.8, 1), (0, 1));
            case "pentagon": return Polygon((0.5, 0), (1, 0.38), (0.81, 1), (0.19, 1), (0, 0.38));
            case "hexagon": return Polygon((0.25, 0), (0.75, 0), (1, 0.5), (0.75, 1), (0.25, 1), (0, 0.5));
            case "octagon": return Polygon((0.3, 0), (0.7, 0), (1, 0.3), (1, 0.7), (0.7, 1), (0.3, 1), (0, 0.7), (0, 0.3));
            case "chevron": return Polygon((0, 0), (0.75, 0), (1, 0.5), (0.75, 1), (0, 1), (0.25, 0.5));
            case "rightArrow": return Polygon((0, 0.25), (0.6, 0.25), (0.6, 0), (1, 0.5), (0.6, 1), (0.6, 0.75), (0, 0.75));
            case "leftArrow": return Polygon((1, 0.25), (0.4, 0.25), (0.4, 0), (0, 0.5), (0.4, 1), (0.4, 0.75), (1, 0.75));
            case "upArrow": return Polygon((0.25, 1), (0.25, 0.4), (0, 0.4), (0.5, 0), (1, 0.4), (0.75, 0.4), (0.75, 1));
            case "downArrow": return Polygon((0.25, 0), (0.25, 0.6), (0, 0.6), (0.5, 1), (1, 0.6), (0.75, 0.6), (0.75, 0));
            case "plus" or "mathPlus":
                return Polygon((0.35, 0), (0.65, 0), (0.65, 0.35), (1, 0.35), (1, 0.65), (0.65, 0.65), (0.65, 1), (0.35, 1), (0.35, 0.65), (0, 0.65), (0, 0.35), (0.35, 0.35));
            case "star5":
                return Polygon(Enumerable.Range(0, 10).Select(index =>
                {
                    var angle = index * Math.PI / 5 - Math.PI / 2;
                    var reach = index % 2 == 0 ? 0.5 : 0.2;
                    return (0.5 + Math.Cos(angle) * reach, 0.5 + Math.Sin(angle) * reach + 0.03);
                }).ToArray());
            case "line" or "straightConnector1" or "bentConnector3" or "curvedConnector3":
                return Segment(device, new Vector2(x, y), new Vector2(x + w, y + h));
            default: return CanvasGeometry.CreateRectangle(device, x, y, w, h);
        }
    }

    static CanvasGeometry Segment(ICanvasResourceCreator device, Vector2 from, Vector2 to)
    {
        using var builder = new CanvasPathBuilder(device);
        builder.BeginFigure(from);
        builder.AddLine(to);
        builder.EndFigure(CanvasFigureLoop.Open);
        return CanvasGeometry.CreatePath(builder);
    }

    static float Shortfall((string Kind, double Width, double Length)? head, float lineWidth) =>
        head is { Kind: "triangle" or "stealth" } ? (float)head.Value.Length * lineWidth / 2 : 0;

    static void DrawHead(CanvasDrawingSession session, (string Kind, double Width, double Length) head, Vector2 tip, Vector2 direction, float lineWidth, Color ink)
    {
        float length = (float)head.Length * lineWidth, width = (float)head.Width * lineWidth;
        var across = new Vector2(-direction.Y, direction.X);
        Vector2 Point(float back, float side) => tip - direction * back + across * side;
        switch (head.Kind)
        {
            case "triangle":
                using (var shape = CanvasGeometry.CreatePolygon(session, [tip, Point(length, width / 2), Point(length, -width / 2)])) session.FillGeometry(shape, ink);
                break;
            case "stealth":
                using (var shape = CanvasGeometry.CreatePolygon(session, [tip, Point(length, width / 2), Point(length * 0.6f, 0), Point(length, -width / 2)])) session.FillGeometry(shape, ink);
                break;
            case "diamond":
                using (var shape = CanvasGeometry.CreatePolygon(session, [Point(-length / 2, 0), Point(0, width / 2), Point(length / 2, 0), Point(0, -width / 2)])) session.FillGeometry(shape, ink);
                break;
            case "oval":
                var points = Enumerable.Range(0, 24).Select(step =>
                {
                    var angle = step / 24f * 2 * MathF.PI;
                    return Point(-MathF.Cos(angle) * length / 2, MathF.Sin(angle) * width / 2);
                }).ToArray();
                using (var shape = CanvasGeometry.CreatePolygon(session, points)) session.FillGeometry(shape, ink);
                break;
            default:
                using (var builder = new CanvasPathBuilder(session))
                {
                    builder.BeginFigure(Point(length, width / 2));
                    builder.AddLine(tip);
                    builder.AddLine(Point(length, -width / 2));
                    builder.EndFigure(CanvasFigureLoop.Open);
                    using var shape = CanvasGeometry.CreatePath(builder);
                    session.DrawGeometry(shape, ink, lineWidth);
                }
                break;
        }
    }

    static void DrawOutline(CanvasDrawingSession session, Shape shape, Rect rect, CanvasGeometry outline, Matrix3x2 turn)
    {
        var path = outline;
        var heads = shape.Line != null && shape.IsLine && (shape.Start != null || shape.End != null);
        var inset = OutlineRect(shape, rect);
        Vector2 start = new((float)inset.X, (float)inset.Y), end = new((float)inset.Right, (float)inset.Bottom);
        var span = Vector2.Distance(start, end);
        var direction = span > 0 ? (end - start) / span : new Vector2(1, 0);
        var width = (float)Math.Max(0.5, shape.LineWidth);
        CanvasGeometry? shortened = null;
        var firstDirection = direction;
        var lastDirection = direction;
        if (shape.Directions is [var sx, var sy, var ex, var ey])
        {
            firstDirection = new Vector2(sx, sy);
            lastDirection = new Vector2(ex, ey);
        }
        else if (heads)
        {
            var back = Math.Min(span / 2, Shortfall(shape.Start, width));
            var forward = Math.Min(span / 2, Shortfall(shape.End, width));
            path = shortened = Segment(session, start + direction * back, end - direction * forward);
        }
        try
        {
            if (shape.Stops is { Count: > 0 } stops)
            {
                using var brush = GradientBrush(session, shape, rect, stops, turn);
                session.FillGeometry(path, brush);
            }
            else if (shape.PatternCells is { Length: 64 } cells)
            {
                if (cells.Contains('?'))
                {
                    Color fore = shape.PatternFore, back = shape.PatternBack;
                    session.FillGeometry(path, Color.FromArgb(255, (byte)((fore.R + back.R) / 2), (byte)((fore.G + back.G) / 2), (byte)((fore.B + back.B) / 2)));
                }
                else
                {
                    using var tile = CanvasBitmap.CreateFromColors(session, cells.Select(cell => cell == '1' ? shape.PatternFore : shape.PatternBack).ToArray(), 8, 8);
                    using var brush = new CanvasImageBrush(session, tile)
                    {
                        ExtendX = CanvasEdgeBehavior.Wrap, ExtendY = CanvasEdgeBehavior.Wrap, Interpolation = CanvasImageInterpolation.NearestNeighbor,
                        Transform = Matrix3x2.CreateScale(0.75f) * Matrix3x2.CreateTranslation((float)rect.X, (float)rect.Y),
                    };
                    session.FillGeometry(path, brush);
                }
            }
            else if (shape.Fill is { } fill)
            {
                session.FillGeometry(path, fill);
            }
            if (shape.Line is not { } line) return;
            using var style = new CanvasStrokeStyle();
            if (shape.RoundCaps) style.StartCap = style.EndCap = style.DashCap = CanvasCapStyle.Round;
            if (shape.Dashes is { Length: > 0 } dashes) style.CustomDashStyle = dashes.Select(dash => (float)dash).ToArray();
            session.DrawGeometry(path, line, width, style);
            if (!heads) return;
            if (shape.Start is { } first) DrawHead(session, first, start, -firstDirection, width, line);
            if (shape.End is { } last) DrawHead(session, last, end, lastDirection, width, line);
        }
        finally
        {
            shortened?.Dispose();
        }
    }

    internal static ICanvasBrush GradientBrush(CanvasDrawingSession session, Shape shape, Rect rect, List<(double Position, Color Color)> stops, Matrix3x2 turn)
    {
        var colors = stops.Select(stop => new CanvasGradientStop { Position = (float)stop.Position, Color = stop.Color }).ToArray();
        var unturned = Matrix3x2.Identity;
        if (!shape.GradientTurns && Matrix3x2.Invert(turn, out var inverse)) unturned = inverse;
        var stretched = Matrix3x2.CreateScale((float)Math.Max(rect.Width, 0.01), (float)Math.Max(rect.Height, 0.01)) * Matrix3x2.CreateTranslation((float)rect.X, (float)rect.Y);
        if (shape.GradientFocus is { Length: 4 } focus)
        {
            var center = new Vector2((float)(focus[0] + 1 - focus[2]) / 2, (float)(focus[1] + 1 - focus[3]) / 2);
            var radius = new[] { Vector2.Zero, Vector2.UnitX, Vector2.UnitY, Vector2.One }.Max(corner => Vector2.Distance(corner, center));
            return new CanvasRadialGradientBrush(session, colors) { Center = center, RadiusX = Math.Max(radius, 0.01f), RadiusY = Math.Max(radius, 0.01f), Transform = stretched * unturned };
        }
        var box = shape.GradientScaled ? new Rect(0, 0, 1, 1) : rect;
        var radians = (shape.GradientAngle ?? 0) * Math.PI / 180;
        var along = new Vector2((float)Math.Cos(radians), (float)Math.Sin(radians));
        var half = (float)(Math.Abs(along.X) * box.Width + Math.Abs(along.Y) * box.Height) / 2;
        var middle = Middle(box);
        return new CanvasLinearGradientBrush(session, colors)
        {
            StartPoint = middle - along * half, EndPoint = middle + along * half, Transform = (shape.GradientScaled ? stretched : Matrix3x2.Identity) * unturned,
        };
    }

    static Rect TextArea(Shape shape, Rect rect)
    {
        if (shape.Insets is not { Length: 4 } insets) return Inset(OutlineRect(shape, rect), 7, 4);
        return new Rect(rect.X + insets[0], rect.Y + insets[1], Math.Max(1, rect.Width - insets[0] - insets[2]), Math.Max(1, rect.Height - insets[1] - insets[3]));
    }

    static void DrawText(CanvasDrawingSession session, Shape shape, Rect rect, bool dark, double scale)
    {
        var ink = shape.Fill == null && dark ? Color.FromArgb(255, 255, 255, 255) : Color.FromArgb(255, 0, 0, 0);
        var fallback = shape.TextColor ?? (shape.IsTextBox || shape.Fill == null ? ink : Color.FromArgb(255, 255, 255, 255));
        var area = TextArea(shape, rect);
        var saved = session.Transform;
        if (shape.Direction is "down" or "up")
        {
            var middle = Middle(area);
            session.Transform = Matrix3x2.CreateRotation(shape.Direction == "down" ? MathF.PI / 2 : -MathF.PI / 2) * Matrix3x2.CreateTranslation(middle) * saved;
            area = new Rect(-area.Height / 2, -area.Width / 2, area.Height, area.Width);
        }
        var paragraphs = shape.Paragraphs ?? [new ShapeParagraph { Runs = [new ShapeRun { Text = shape.Text, Size = shape.FontSize ?? 11 }] }];
        CanvasTextLayout Layout(ShapeParagraph paragraph, int skip, double width)
        {
            var text = string.Concat(paragraph.Runs.Select(run => run.Text));
            var first = paragraph.Runs.FirstOrDefault();
            using var format = new CanvasTextFormat
            {
                FontFamily = first?.Family ?? "Segoe UI", FontSize = (float)((first?.Size ?? 11) * scale), WordWrapping = CanvasWordWrapping.Wrap,
                HorizontalAlignment = (paragraph.Align ?? (shape.Paragraphs != null && shape.IsTextBox ? "left" : "center")) switch
                {
                    "center" => CanvasHorizontalAlignment.Center, "right" => CanvasHorizontalAlignment.Right,
                    "both" => CanvasHorizontalAlignment.Justified, _ => CanvasHorizontalAlignment.Left,
                },
            };
            if (shape.Paragraphs == null) format.HorizontalAlignment = shape.IsTextBox ? CanvasHorizontalAlignment.Left : CanvasHorizontalAlignment.Center;
            if (paragraph.LineMultiple is { } multiple && Math.Abs(multiple - 1) > 0.01)
            {
                format.LineSpacingMode = CanvasLineSpacingMode.Proportional;
                format.LineSpacing = (float)multiple;
                format.LineSpacingBaseline = (float)multiple;
            }
            var layout = new CanvasTextLayout(session, text[skip..], format, (float)width, 0);
            var at = 0;
            foreach (var run in paragraph.Runs)
            {
                var removed = Math.Min(skip, run.Text.Length);
                skip -= removed;
                var length = run.Text.Length - removed;
                if (length == 0) continue;
                if (run.Family != null) layout.SetFontFamily(at, length, run.Family);
                layout.SetFontSize(at, length, (float)((run.Size ?? 11) * scale));
                if (run.Bold) layout.SetFontWeight(at, length, new FontWeight { Weight = 700 });
                if (run.Italic) layout.SetFontStyle(at, length, FontStyle.Italic);
                if (run.Underline) layout.SetUnderline(at, length, true);
                if (run.Strike) layout.SetStrikethrough(at, length, true);
                layout.SetColor(at, length, run.Color ?? fallback);
                at += length;
            }
            return layout;
        }

        var laid = new List<(CanvasTextLayout Layout, float Before, float After)>();
        try
        {
            if (shape.PreviousBoxes != null || shape.TextColumns > 1)
            {
                var previous = shape.PreviousBoxes ?? [];
                int index = 0, skip = 0, count = shape.TextColumns;
                double gap = Math.Min(shape.ColumnGap, Math.Max(0, (area.Width - count) / Math.Max(1, count - 1)));
                double span = Math.Max(1, (area.Width - gap * (count - 1)) / count);
                for (int i = -previous.Count; i < count; i++)
                {
                    bool current = i >= 0;
                    var box = current ? (Width: span, Height: area.Height) : previous[previous.Count + i];
                    double left = area.X + (shape.RtlColumns ? count - i - 1 : i) * (span + gap);
                    double y = 0;
                    while (index < paragraphs.Count)
                    {
                        var paragraph = paragraphs[index];
                        if (skip == 0) y += paragraph.Before * scale;
                        using var layout = Layout(paragraph, skip, box.Width);
                        double start = y;
                        foreach (var metric in layout.LineMetrics)
                        {
                            if (y + metric.Height > box.Height + 0.01) break;
                            y += metric.Height;
                            skip += metric.CharacterCount;
                        }
                        if (current && y > start)
                        {
                            using var clip = session.CreateLayer(1, new Rect(left, area.Y + start, box.Width, y - start));
                            session.DrawTextLayout(layout, (float)left, (float)(area.Y + start), fallback);
                        }
                        if (skip < paragraph.Runs.Sum(run => run.Text.Length)) break;
                        index++;
                        skip = 0;
                        y += paragraph.After * scale;
                    }
                }
                return;
            }
            float height = 0;
            foreach (var paragraph in paragraphs)
            {
                var layout = Layout(paragraph, 0, area.Width);
                var before = (float)(paragraph.Before * scale);
                var after = (float)(paragraph.After * scale);
                laid.Add((layout, before, after));
                height += before + (float)layout.LayoutBounds.Height + after;
            }
            if (laid.Count > 0) height -= laid[^1].After;
            var shown = Math.Min(height, (float)area.Height);
            var top = (shape.Anchor ?? (shape.IsTextBox ? "t" : "ctr")) switch
            {
                "t" => (float)area.Y,
                "b" => (float)area.Bottom - shown,
                _ => (float)(area.Y + area.Height / 2) - shown / 2,
            };
            using var layer = height > area.Height + 0.5 ? session.CreateLayer(1, new Rect(area.X, top, area.Width, shown)) : null;
            foreach (var (layout, before, after) in laid)
            {
                top += before;
                session.DrawTextLayout(layout, (float)area.X, top, fallback);
                top += (float)layout.LayoutBounds.Height + after;
            }
        }
        finally
        {
            foreach (var (layout, _, _) in laid) layout.Dispose();
            session.Transform = saved;
        }
    }
}
