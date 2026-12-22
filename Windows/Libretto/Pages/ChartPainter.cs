using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Brushes;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;
using Windows.UI;
using Windows.UI.Text;

namespace Libretto.Pages;

/// Draws a chart from its values as the Mac draws it: title, plot, axes and legend. Everything here is in points.
static class ChartPainter
{
    static readonly Color[] Palette = new[] { "4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "264478", "9E480E" }.Select(Tone.Hex).ToArray();
    static readonly Color White = Color.FromArgb(255, 255, 255, 255), Black = Color.FromArgb(255, 0, 0, 0), Ink = Color.FromArgb(255, 85, 85, 85);
    static readonly Color Grid = Color.FromArgb(255, 217, 217, 217), Axis = Color.FromArgb(255, 128, 128, 128);

    public static void Draw(CanvasDrawingSession session, Picture picture, Rect frame, Func<Picture, CanvasBitmap?> source)
    {
        if (picture.Chart is not { } chart || picture.Width <= 0 || picture.Height <= 0) return;
        var before = session.Transform;
        session.Transform = Matrix3x2.CreateScale((float)(frame.Width / picture.Width), (float)(frame.Height / picture.Height)) * Matrix3x2.CreateTranslation((float)frame.X, (float)frame.Y) * before;
        try
        {
            new Drawing(session, chart, source).Draw(new Rect(0, 0, picture.Width, picture.Height));
        }
        finally
        {
            session.Transform = before;
        }
    }

    sealed class Drawing(CanvasDrawingSession session, Chart chart, Func<Picture, CanvasBitmap?> source)
    {
        string KindOf(int index) => chart.AllSeries[index].Kind ?? chart.Kind;

        ICanvasBrush? Gradient(Shape? style, Rect frame) =>
            style?.Stops is { Count: > 0 } stops && frame.Width > 0 && frame.Height > 0
                ? ShapePainter.GradientBrush(session, style, frame, stops, Matrix3x2.Identity) : null;

        void DrawSeries(CanvasGeometry path, int index)
        {
            using var ink = Gradient(chart.AllSeries[index].Gradient, path.ComputeBounds());
            if (ink != null) session.DrawGeometry(path, ink, 2);
            else session.DrawGeometry(path, SeriesColor(index), 2);
        }

        Color SeriesColor(int index) => chart.AllSeries[index].Color ?? Palette[index % Palette.Length];

        Color SliceColor(int index) =>
            chart.AllSeries.Count > 0 && chart.AllSeries[0].PointColors.TryGetValue(index, out var own) ? own : Palette[index % Palette.Length];

        static CanvasTextFormat Format(float size, bool bold = false, CanvasHorizontalAlignment alignment = CanvasHorizontalAlignment.Left) => new()
        {
            FontFamily = "Segoe UI", FontSize = size, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = alignment,
            FontWeight = new FontWeight { Weight = (ushort)(bold ? 700 : 400) },
        };

        Size Measure(string text, float size, bool bold = false)
        {
            using var format = Format(size, bold);
            using var layout = new CanvasTextLayout(session, text, format, 0, 0);
            return new Size(layout.LayoutBounds.Width, layout.LayoutBounds.Height);
        }

        void Label(string text, double x, double y, CanvasHorizontalAlignment alignment = CanvasHorizontalAlignment.Center, double width = 60)
        {
            using var format = Format(8, false, alignment);
            var left = alignment == CanvasHorizontalAlignment.Center ? x - width / 2 : alignment == CanvasHorizontalAlignment.Right ? x - width : x;
            session.DrawText(text, new Rect(left, y, width, 11), Ink, format);
        }

        static string Number(double value) => value.ToString("#,0.##", System.Globalization.CultureInfo.CurrentCulture);

        public void Draw(Rect bounds)
        {
            session.FillRectangle(bounds, White);
            var area = new Rect(bounds.X + 8, bounds.Y + 8, Math.Max(0, bounds.Width - 16), Math.Max(0, bounds.Height - 16));
            area = new Rect(area.X, area.Y + chart.HeadingInset, area.Width, Math.Max(0, area.Height - chart.HeadingInset));
            var round = chart.Kind is "pie" or "doughnut";
            var names = chart.Kind == "surface" ? chart.BandRanges : round ? chart.Categories : chart.AllSeries.Select(series => series.Name).ToList();
            var inset = chart.LegendInset;
            if (chart.Legend is "l" or "r" or "tr")
                area = new Rect(area.X + (chart.Legend == "l" ? inset : 0), area.Y, Math.Max(0, area.Width - inset), area.Height);
            else if (chart.Legend is "b" or "t")
                area = new Rect(area.X, area.Y + (chart.Legend == "t" ? inset : 0), area.Width, Math.Max(0, area.Height - inset));
            if (chart.AxisFrame is [var x, var y, var w, var h])
            {
                area = new Rect(x, y, w, h);
                foreach (var label in chart.AxisTitles)
                {
                    var size = Measure(label.Text, label.Size, label.Bold);
                    var scale = Math.Min(1, label.Width / Math.Max(1, (float)size.Width));
                    using var format = Format(label.Size, label.Bold);
                    var saved = session.Transform;
                    try
                    {
                        session.Transform = Matrix3x2.CreateScale(scale, 1) * Matrix3x2.CreateRotation(label.Rotation * MathF.PI / 180)
                            * Matrix3x2.CreateTranslation(label.X, label.Y) * saved;
                        session.DrawText(label.Text, -(float)size.Width / 2, -(float)size.Height / 2, label.Ink, format);
                    }
                    finally { session.Transform = saved; }
                }
            }
            if (chart.BandColors.Count > 0) DrawSurface(area);
            else if (round) DrawPie(area);
            else if (chart.Kind == "radar") DrawRadar(area);
            else if (chart.Kind is "scatter" or "bubble") DrawMarkers(area);
            else DrawAxes(area);
            if (chart.LegendFrame.Length == 4) DrawLegend(names, round);
            if (chart.HeadingFrame.Length == 4) DrawHeading();
        }

        void DrawHeading()
        {
            var frame = chart.HeadingFrame;
            var box = new Rect(frame[0], frame[1], frame[2], frame[3]);
            if (chart.HeadingFill is { } fill) session.FillRectangle(box, fill);
            if (chart.HeadingBorder is { } border && chart.HeadingStroke > 0) session.DrawRectangle(box, border, chart.HeadingStroke);
            var y = box.Y + (box.Height - chart.HeadingLines.Sum(line => line.Advance)) / 2;
            foreach (var line in chart.HeadingLines)
            {
                var text = string.Concat(line.Runs.Select(run => run.Text));
                using var format = Format(11);
                using var layout = new CanvasTextLayout(session, text, format, 0, 0);
                int at = 0;
                foreach (var run in line.Runs)
                {
                    int length = run.Text.Length;
                    if (length == 0) continue;
                    if (run.Family.Length > 0) layout.SetFontFamily(at, length, run.Family);
                    layout.SetFontSize(at, length, run.Size);
                    if (run.Bold) layout.SetFontWeight(at, length, new FontWeight { Weight = 700 });
                    if (run.Italic) layout.SetFontStyle(at, length, FontStyle.Italic);
                    layout.SetColor(at, length, run.Ink);
                    at += length;
                }
                var size = layout.LayoutBounds;
                var height = line.Advance;
                var scale = Math.Min(1, Math.Max(1, box.Width - 6) / Math.Max(1, size.Width));
                var saved = session.Transform;
                try
                {
                    session.Transform = Matrix3x2.CreateScale((float)scale, 1)
                        * Matrix3x2.CreateTranslation((float)(box.X + box.Width / 2), (float)(y + height / 2)) * saved;
                    session.DrawTextLayout(layout, -(float)size.Width / 2, -(float)size.Height / 2, Black);
                }
                finally { session.Transform = saved; }
                y += height;
            }
        }

        void DrawLegend(List<string> names, bool round)
        {
            var frame = chart.LegendFrame;
            var box = new Rect(frame[0], frame[1], frame[2], frame[3]);
            if (chart.LegendFill is { } fill) session.FillRectangle(box, fill);
            if (chart.LegendBorder is { } border && chart.LegendStroke > 0) session.DrawRectangle(box, border, chart.LegendStroke);
            foreach (var (index, x, y, width, size, ink, bold, italic, family) in chart.LegendKeys)
            {
                var height = Math.Max(11, Math.Ceiling(size * 1.4));
                var rect = new Rect(x, y + (height - 7) / 2, 7, 7);
                var style = round ? chart.AllSeries.FirstOrDefault()?.GradientAt(index) : chart.Kind == "surface" ? null : chart.AllSeries[index].Gradient;
                using var brush = Gradient(style, rect);
                if (brush != null) session.FillRectangle(rect, brush);
                else session.FillRectangle(rect, chart.Kind == "surface" ? chart.BandColors[index] : round ? SliceColor(index) : SeriesColor(index));
                using var format = Format(size, bold);
                if (italic) format.FontStyle = FontStyle.Italic;
                if (family.Length > 0) format.FontFamily = family;
                session.DrawText(names[index], new Rect(x + 10, y, Math.Max(1, width - 10), height), ink, format);
            }
        }

        /// A round number of steps from zero to past the largest value.
        static (double Top, double Step) Scale(double maximum)
        {
            if (maximum <= 0) return (1, 0.2);
            var rough = maximum / 5;
            var magnitude = Math.Pow(10, Math.Floor(Math.Log10(rough)));
            var step = new[] { 1.0, 2, 2.5, 5, 10 }.Select(factor => factor * magnitude).Where(candidate => candidate >= rough).DefaultIfEmpty(rough).First();
            return (Math.Ceiling(maximum / step) * step, step);
        }

        void Line(double x1, double y1, double x2, double y2, Color color, float width) =>
            session.DrawLine((float)x1, (float)y1, (float)x2, (float)y2, color, width);

        CanvasGeometry Path(IReadOnlyList<Vector2> points, bool closed)
        {
            using var builder = new CanvasPathBuilder(session);
            builder.BeginFigure(points[0]);
            for (var index = 1; index < points.Count; index++) builder.AddLine(points[index]);
            builder.EndFigure(closed ? CanvasFigureLoop.Closed : CanvasFigureLoop.Open);
            return CanvasGeometry.CreatePath(builder);
        }

        void DrawSurface(Rect area)
        {
            var dx = Math.Min(24, area.Width * 0.12);
            var dy = Math.Min(17, area.Height * 0.12);
            Vector2 Point(double x, double y) => new((float)(area.X + dx + x * (area.Width - 2 * dx)),
                (float)(area.Y + dy + y * (area.Height - 2 * dy)));
            using var edges = new CanvasStrokeStyle { LineJoin = CanvasLineJoin.Round };
            foreach (var mark in chart.SurfaceMarks)
            {
                var ink = chart.BandColors[(int)mark[0]];
                var points = new List<Vector2>();
                for (int i = 1; i < mark.Length; i += 2) points.Add(Point(mark[i], mark[i + 1]));
                using var path = Path(points, points.Count > 2);
                if (points.Count > 2)
                {
                    var band = (int)mark[0];
                    var style = chart.Kind != "surface" && band < chart.AllSeries.Count ? chart.AllSeries[band].Gradient : null;
                    using var brush = Gradient(style, path.ComputeBounds());
                    if (brush is null) session.FillGeometry(path, ink);
                    else session.FillGeometry(path, brush);
                }
                session.DrawGeometry(path, ink, points.Count > 2 ? 1.25f : 1, edges);
            }
            foreach (var label in chart.SurfaceLabels)
            {
                var p = Point(label.X, label.Y);
                Label(label.Text, p.X, p.Y - 5, width: 44);
            }
        }

        void DrawDataLabels(Rect plot, Rect area)
        {
            if (area.Width < 8 || area.Height < 12) return;
            foreach (var item in chart.DataLabels)
            {
                var lines = item.Text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries).Take(4).ToArray();
                if (lines.Length == 0) continue;
                var width = Math.Min(area.Width, Math.Ceiling(lines.Max(line => Measure(line, 8).Width)) + 6);
                var height = lines.Length * 10 + 2;
                var x = plot.X + item.X * plot.Width + item.DX * (width / 2 + 2);
                var y = plot.Y + item.Y * plot.Height + item.DY * (height / 2 + 2);
                var left = Math.Max(area.X, Math.Min(area.Right - width, (item.EdgeX ? 0 : x - width / 2) + item.ShiftX));
                var top = Math.Max(area.Y, Math.Min(area.Bottom - height, (item.EdgeY ? 0 : y - height / 2) + item.ShiftY));
                if (item.Weight > 0)
                {
                    var sx = plot.X + item.StartX * plot.Width;
                    var sy = plot.Y + item.StartY * plot.Height;
                    Line(sx, sy, Math.Clamp(sx, left, left + width), Math.Clamp(sy, top, top + height), item.Ink, item.Weight);
                }
                session.FillRectangle(new Rect(left, top, width, Math.Min(height, area.Height)), Color.FromArgb(224, 255, 255, 255));
                for (int i = 0; i < lines.Length && top + (i + 1) * 10 <= area.Bottom; i++)
                    Label(lines[i], left + width / 2, top + i * 10 + 1, width: width - 2);
            }
        }

        double TickWidth(string[] labels, Rect area) =>
            Math.Max(26, Math.Min(area.Width / 4, Math.Ceiling(labels.Select(label => Measure(label, 8).Width).DefaultIfEmpty().Max()) + 2));

        void DrawLinePath(int index, Rect plot)
        {
            if (chart.AllSeries[index].LinePath is not { Count: > 0 } commands) return;
            using var builder = new CanvasPathBuilder(session);
            bool open = false;
            foreach (var command in commands)
            {
                Vector2 Point(int i) => new((float)(plot.X + command[i] * plot.Width), (float)(plot.Bottom - command[i + 1] * plot.Height));
                if (command.Length == 2)
                {
                    if (open) builder.EndFigure(CanvasFigureLoop.Open);
                    builder.BeginFigure(Point(0));
                    open = true;
                }
                else if (open && command.Length == 6) builder.AddCubicBezier(Point(0), Point(2), Point(4));
            }
            if (!open) return;
            builder.EndFigure(CanvasFigureLoop.Open);
            using var path = CanvasGeometry.CreatePath(builder);
            DrawSeries(path, index);
        }

        void DrawSymbol(int i, int index, Vector2 center)
        {
            var series = chart.AllSeries[i];
            var style = series.Symbols.GetValueOrDefault(index) ?? series.Symbol;
            if (style is { Name: "none" }) return;
            var radius = (style?.Size ?? 5) / 2;
            if (style?.Image is Picture image && source(image) is { } bitmap)
            {
                session.DrawImage(bitmap, new Rect(center.X - radius, center.Y - radius, radius * 2, radius * 2), bitmap.Bounds);
                return;
            }
            var ink = series.PointColors.GetValueOrDefault(index, SeriesColor(i));
            using var path = style is { Vertices.Length: > 0 }
                ? Path(style.Vertices.Select(v => center + v * radius).ToArray(), true)
                : CanvasGeometry.CreateCircle(session, center, radius);
            if (style?.Hollow != true)
            {
                using var brush = Gradient(style?.Fill == null ? series.GradientAt(index) : null, path.ComputeBounds());
                if (brush != null) session.FillGeometry(path, brush);
                else session.FillGeometry(path, style?.Fill ?? ink);
            }
            if (style is { Stroke: > 0 }) session.DrawGeometry(path, style.Outline ?? ink, style.Stroke);
        }

        void DrawMarkers(Rect area)
        {
            var tickWidth = TickWidth(chart.YTickLabels, area);
            if (chart.XTicks.Length == 0 || chart.YTicks.Length == 0) return;
            var unit = Math.Min(area.Width, area.Height) / 12;
            var padding = Math.Max(3, unit * chart.AllSeries.SelectMany(s => s.Markers).Select(m => m.Size).DefaultIfEmpty().Max());
            if (chart.Kind == "scatter")
                foreach (var series in chart.AllSeries)
                    foreach (var style in series.Symbols.Values.Append(series.Symbol))
                        if (style != null && style.Name != "none") padding = Math.Max(padding, (style.Size + style.Stroke) / 2);
            if (area.Width <= tickWidth + 16 + 2 * padding || area.Height <= 16 + 2 * padding) return;
            var plot = new Rect(area.X + tickWidth + 4 + padding, area.Y + padding, area.Width - tickWidth - 16 - 2 * padding, area.Height - 16 - 2 * padding);
            for (int i = 0; i < chart.XTickPositions.Length; i++)
            {
                double x = plot.X + plot.Width * chart.XTickPositions[i];
                Line(x, plot.Y, x, plot.Bottom, Grid, 0.5f);
                Label(chart.XTickLabels.ElementAtOrDefault(i) ?? Number(chart.XTicks[i]), x, area.Bottom - 12,
                      CanvasHorizontalAlignment.Center, plot.Width / Math.Max(1, chart.XTicks.Length - 1));
            }
            for (int i = 0; i < chart.YTickPositions.Length; i++)
            {
                double y = plot.Bottom - plot.Height * chart.YTickPositions[i];
                Line(plot.X, y, plot.Right, y, Grid, 0.5f);
                Label(chart.YTickLabels.ElementAtOrDefault(i) ?? Number(chart.YTicks[i]), area.X + tickWidth, y - 5, CanvasHorizontalAlignment.Right, tickWidth);
            }
            for (int i = 0; i < chart.AllSeries.Count; i++)
            {
                var series = chart.AllSeries[i];
                foreach (var s in series.Segments)
                    session.DrawLine((float)(plot.X + plot.Width * s[0]), (float)(plot.Bottom - plot.Height * s[1]),
                                     (float)(plot.X + plot.Width * s[2]), (float)(plot.Bottom - plot.Height * s[3]), SeriesColor(i));
                DrawLinePath(i, plot);
                foreach (var m in series.Markers)
                {
                    var color = series.PointColors.TryGetValue(m.Index, out var pointColor) ? pointColor : SeriesColor(i);
                    color.A = 204;
                    var center = new Vector2((float)(plot.X + plot.Width * m.X), (float)(plot.Bottom - plot.Height * m.Y));
                    if (chart.Kind == "scatter")
                    {
                        DrawSymbol(i, m.Index, center);
                        continue;
                    }
                    var radius = (float)(unit * m.Size);
                    using var brush = Gradient(series.GradientAt(m.Index), new Rect(center.X - radius, center.Y - radius, radius * 2, radius * 2));
                    if (brush != null) session.FillCircle(center, radius, brush);
                    else session.FillCircle(center, radius, color);
                }
            }
            DrawDataLabels(plot, area);
        }

        void DrawRadar(Rect area)
        {
            var count = Math.Max(chart.Categories.Count, chart.AllSeries.Select(series => series.Values.Length).DefaultIfEmpty(0).Max());
            if (count <= 2) return;
            var (top, step) = Scale(chart.AllSeries.SelectMany(series => series.Values).DefaultIfEmpty(0).Max());
            var center = new Vector2((float)(area.X + area.Width / 2), (float)(area.Y + area.Height / 2) + 4);
            var radius = (float)Math.Max(1, Math.Min(area.Width, area.Height) / 2 - 14);
            Vector2 Point(int index, double fraction)
            {
                var angle = index / (double)count * 2 * Math.PI - Math.PI / 2;
                return new Vector2(center.X + (float)(Math.Cos(angle) * radius * fraction), center.Y + (float)(Math.Sin(angle) * radius * fraction));
            }
            for (var value = step; value <= top + step / 2; value += step)
            {
                using var ring = Path(Enumerable.Range(0, count).Select(index => Point(index, value / top)).ToList(), true);
                session.DrawGeometry(ring, Grid, 0.5f);
            }
            for (var index = 0; index < count; index++)
            {
                var outer = Point(index, 1);
                session.DrawLine(center, outer, Grid, 0.5f);
                if (index < chart.Categories.Count) Label(chart.Categories[index], outer.X, outer.Y >= center.Y ? outer.Y + 2 : outer.Y - 12);
            }
            for (var seriesIndex = 0; seriesIndex < chart.AllSeries.Count; seriesIndex++)
            {
                var points = chart.AllSeries[seriesIndex].Values.Take(count).Select((value, index) => Point(index, Math.Max(0, value) / top)).ToList();
                if (points.Count == 0) continue;
                using var path = Path(points, true);
                var series = chart.AllSeries[seriesIndex];
                if (!series.HideLine) DrawSeries(path, seriesIndex);
                if (series.Symbol != null)
                    for (int j = 0; j < points.Count; j++) DrawSymbol(seriesIndex, j, points[j]);
            }
            DrawDataLabels(new Rect(center.X - radius, center.Y - radius, radius * 2, radius * 2), area);
        }

        void DrawPie(Rect area)
        {
            var diameter = chart.OutsideLabels ? Math.Min(area.Width * 0.66, area.Height * 0.86) : Math.Min(area.Width, area.Height);
            var outer = (float)diameter / 2;
            var center = new Vector2((float)(area.X + area.Width / 2), (float)(area.Y + area.Height / 2));
            if (chart.PieFaces.Count > 0)
            {
                var height = chart.OutsideLabels ? diameter : Math.Min(area.Width / chart.PieAspect, area.Height);
                var width = height * chart.PieAspect;
                var plot = new Rect(center.X - width / 2, center.Y - height / 2, width, height);
                foreach (var line in chart.PieLines)
                    Line(plot.X + width * line[0], plot.Y + height * line[1], plot.X + width * line[2], plot.Y + height * line[3],
                         chart.PieLineColor, chart.PieLineWidth);
                foreach (var face in chart.PieFaces)
                {
                    var data = chart.AllSeries[(int)face[0]];
                    var pointIndex = (int)face[1];
                    var ink = data.PointColors.TryGetValue(pointIndex, out var color) ? color : Palette[pointIndex % Palette.Length];
                    var points = new List<Vector2>();
                    for (int i = 3; i < face.Length; i += 2)
                        points.Add(new Vector2((float)(plot.X + face[i] * plot.Width), (float)(plot.Y + face[i + 1] * plot.Height)));
                    using var path = Path(points, true);
                    if (face[2] > 0)
                    {
                        session.FillGeometry(path, ink);
                        using var shade = Gradient(face.Length > 11 ? chart.PieShading : null, plot);
                        if (shade != null) session.FillGeometry(path, shade);
                        else session.FillGeometry(path, Color.FromArgb((byte)(face[2] * 255), 0, 0, 0));
                    }
                    else
                    {
                        using var fill = Gradient(data.GradientAt(pointIndex), plot);
                        if (fill != null) session.FillGeometry(path, fill);
                        else session.FillGeometry(path, ink);
                        session.DrawGeometry(path, White, 1);
                    }
                }
                DrawDataLabels(plot, area);
                return;
            }
            var rings = chart.Kind == "doughnut" && chart.Radii.Length == chart.AllSeries.Count + 1;
            var count = rings ? chart.AllSeries.Count : Math.Min(1, chart.AllSeries.Count);
            for (var ring = count - 1; ring >= 0; ring--)
            {
                var radius = rings ? outer * chart.Radii[ring + 1] : outer;
                var series = chart.AllSeries[ring];
                var values = series.Values.Select(value => Math.Max(0, value)).ToList();
                var total = values.Sum();
                if (rings) session.FillCircle(center, radius, White);
                if (total <= 0) continue;
                var angle = -MathF.PI / 2;
                for (var index = 0; index < values.Count; index++)
                {
                    var sweep = (float)(values[index] / total) * 2 * MathF.PI;
                    if (sweep <= 0) continue;
                    using var slice = sweep >= 2 * MathF.PI - 0.001f ? CanvasGeometry.CreateCircle(session, center, radius) : Slice(center, radius, angle, sweep);
                    using var brush = Gradient(series.GradientAt(index), new Rect(center.X - radius, center.Y - radius, radius * 2, radius * 2));
                    if (brush != null) session.FillGeometry(slice, brush);
                    else session.FillGeometry(slice, series.PointColors.TryGetValue(index, out var own) ? own : Palette[index % Palette.Length]);
                    session.DrawGeometry(slice, White, 1);
                    angle += sweep;
                }
            }
            if (chart.Kind == "doughnut") session.FillCircle(center, rings ? outer * chart.Radii[0] : outer / 2, White);
            DrawDataLabels(new Rect(center.X - outer, center.Y - outer, outer * 2, outer * 2), area);
        }

        CanvasGeometry Slice(Vector2 center, float radius, float start, float sweep)
        {
            using var builder = new CanvasPathBuilder(session);
            builder.BeginFigure(center);
            builder.AddLine(center + new Vector2(MathF.Cos(start), MathF.Sin(start)) * radius);
            builder.AddArc(center, radius, radius, start, sweep);
            builder.EndFigure(CanvasFigureLoop.Closed);
            return CanvasGeometry.CreatePath(builder);
        }

        void DrawAxes(Rect area)
        {
            var count = Math.Max(chart.Categories.Count, chart.AllSeries.Select(series => series.Values.Length).DefaultIfEmpty(0).Max());
            if (count <= 0) return;
            var maximum = chart.Stacked
                ? Enumerable.Range(0, count).Max(index => chart.AllSeries.Sum(series => Math.Max(0, index < series.Values.Length ? series.Values[index] : 0)))
                : chart.AllSeries.SelectMany(series => series.Values).DefaultIfEmpty(0).Max();
            var (top, step) = Scale(maximum);
            var horizontal = chart.Kind == "bar";
            var primaryWidth = TickWidth(chart.YTickLabels, area);
            var secondaryWidth = TickWidth(chart.SecondaryTickLabels, area);
            var leftMargin = horizontal ? 50 : primaryWidth + 2;
            var rightMargin = chart.SecondaryTicks.Length > 0 ? secondaryWidth + 4 :
                chart.CategoriesOnTicks ? Math.Min(20, area.Width / 8) : 0;
            var plot = new Rect(area.X + leftMargin, area.Y + 4, Math.Max(1, area.Width - leftMargin - rightMargin - 4), Math.Max(1, area.Height - 18));
            string Tick(double value, bool percent) => percent ? Number(value * 100) + "%" : Number(value);
            var ticks = chart.YTicks;
            if (ticks.Length == 0)
                ticks = Enumerable.Range(0, 11).Select(i => i * step).Where(v => v <= top + step / 2).ToArray();
            for (int i = 0; i < chart.SecondaryTickPositions.Length; i++)
            {
                var text = chart.SecondaryTickLabels.ElementAtOrDefault(i) ?? Tick(chart.SecondaryTicks[i], chart.SecondaryPercentAxis);
                Label(text, plot.Right + 3, plot.Bottom - plot.Height * chart.SecondaryTickPositions[i] - 5, CanvasHorizontalAlignment.Left, secondaryWidth);
            }
            for (var tick = 0; tick < ticks.Length; tick++)
            {
                var value = ticks[tick];
                var fraction = chart.YTickPositions.Length == 0 ? value / top : chart.YTickPositions[tick];
                if (horizontal)
                {
                    var x = plot.X + plot.Width * fraction;
                    Label(chart.YTickLabels.ElementAtOrDefault(tick) ?? Tick(value, chart.PercentAxis), x, plot.Bottom + 3);
                    Line(x, plot.Y, x, plot.Bottom, Grid, 0.5f);
                }
                else
                {
                    var y = plot.Bottom - plot.Height * fraction;
                    Label(chart.YTickLabels.ElementAtOrDefault(tick) ?? Tick(value, chart.PercentAxis), plot.X - 3, y - 5, CanvasHorizontalAlignment.Right, primaryWidth);
                    Line(plot.X, y, plot.Right, y, Grid, 0.5f);
                }
            }
            var band = (horizontal ? plot.Height : plot.Width) / count;
            double Position(int index, double offset = 0)
            {
                var slot = chart.CategoriesOnTicks && count > 1 ? (double)index * count / (count - 1) : index + 0.5 + offset;
                return band * (chart.ReversedCategories ? count - slot : slot);
            }
            for (var index = 0; chart.CategoryLabelInterval > 0 && index < count && index < chart.Categories.Count; index += chart.CategoryLabelInterval)
            {
                if (horizontal) Label(chart.Categories[index], plot.X - 3, plot.Y + Position(index) - 5, CanvasHorizontalAlignment.Right, 46);
                else Label(chart.Categories[index], plot.X + Position(index), plot.Bottom + 3, CanvasHorizontalAlignment.Center, band);
            }
            double At(double value) => value / top;
            // Columns first, then areas and lines over them, as a combined chart draws them.
            var columns = Enumerable.Range(0, chart.AllSeries.Count).Where(index => KindOf(index) is "column" or "bar").ToList();
            if (columns.Count > 0)
            {
                var defaultWidth = 0.7 / Math.Max(1, chart.Stacked ? 1 : columns.Count);
                var stacks = new double[count];
                for (var order = 0; order < columns.Count; order++)
                {
                    var series = chart.AllSeries[columns[order]];
                    var barWidth = band * (series.BarWidth ?? defaultWidth);
                    var offset = series.BarWidth != null ? series.BarOffset : chart.Stacked ? 0 : (order + 0.5) * defaultWidth - 0.35;
                    for (var index = 0; index < series.Values.Length && index < count; index++)
                    {
                        var value = Math.Max(0, series.Values[index]);
                        var from = chart.Stacked ? stacks[index] : 0;
                        var start = Position(index, offset) - barWidth / 2;
                        var (a, b) = index < series.Spans.Count ? series.Spans[index] : (At(from), At(from + value));
                        var length = Math.Abs(b - a);
                        var rect = horizontal
                            ? new Rect(plot.X + plot.Width * Math.Min(a, b), plot.Y + start, plot.Width * length, barWidth)
                            : new Rect(plot.X + start, plot.Bottom - plot.Height * Math.Max(a, b), barWidth, plot.Height * length);
                        using var brush = Gradient(series.GradientAt(index), rect);
                        if (brush != null) session.FillRectangle(rect, brush);
                        else session.FillRectangle(rect, series.PointColors.TryGetValue(index, out var ink) ? ink : SeriesColor(columns[order]));
                        stacks[index] += value;
                    }
                }
            }
            foreach (var candle in chart.Candles)
            {
                var x = plot.X + Position(candle.Index);
                var width = band * candle.Width;
                var close = plot.Bottom - plot.Height * candle.Close;
                var ink = Color.FromArgb(255, 51, 51, 51);
                Line(x, plot.Bottom - plot.Height * candle.High, x, plot.Bottom - plot.Height * candle.Low, ink, 1);
                if (candle.Open is not double value || value == candle.Close)
                    Line(candle.Open == null ? x : x - width / 2, close, x + width / 2, close, ink, 1);
                else
                {
                    var open = plot.Bottom - plot.Height * value;
                    var body = new Rect(x - width / 2, Math.Min(open, close), width, Math.Abs(open - close));
                    session.FillRectangle(body, candle.Fill);
                    session.DrawRectangle(body, ink, 1);
                }
            }
            var others = Enumerable.Range(0, chart.AllSeries.Count).Where(index => !columns.Contains(index) && KindOf(index) != "stock").OrderBy(index => KindOf(index) == "area" ? 0 : 1).ToList();
            foreach (var seriesIndex in others)
            {
                var kind = KindOf(seriesIndex);
                var series = chart.AllSeries[seriesIndex];
                var points = series.Values.Select((value, index) =>
                {
                    var fraction = index < series.Spans.Count ? series.Spans[index].End : At(value);
                    return new Vector2((float)(plot.X + Position(index)), (float)(plot.Bottom - plot.Height * fraction));
                }).ToList();
                if (points.Count == 0) continue;
                var color = SeriesColor(seriesIndex);
                if (kind == "area")
                {
                    var outline = new List<Vector2>(points);
                    for (int j = points.Count - 1; j >= 0; j--)
                    {
                        var start = j < series.Spans.Count ? series.Spans[j].Start : 0;
                        outline.Add(new(points[j].X, (float)(plot.Bottom - plot.Height * start)));
                    }
                    using var path = Path(outline, true);
                    using var brush = Gradient(series.Gradient, path.ComputeBounds());
                    if (brush != null) session.FillGeometry(path, brush);
                    else session.FillGeometry(path, Color.FromArgb(166, color.R, color.G, color.B));
                    continue;
                }
                if (kind == "line" && !series.HideLine && points.Count > 1)
                {
                    if (series.LinePath != null) DrawLinePath(seriesIndex, plot);
                    else
                    {
                        using var path = Path(points, false);
                        DrawSeries(path, seriesIndex);
                    }
                }
                for (int j = 0; j < points.Count; j++)
                    if (!series.Missing.Contains(j)) DrawSymbol(seriesIndex, j, points[j]);
            }
            var annotation = Color.FromArgb(255, 51, 51, 51);
            foreach (var series in chart.AllSeries)
            {
                foreach (var s in series.Segments)
                {
                    if (horizontal)
                        Line(plot.X + plot.Width * s[1], plot.Y + plot.Height * s[0],
                            plot.X + plot.Width * s[3], plot.Y + plot.Height * s[2], annotation, 1);
                    else
                        Line(plot.X + plot.Width * s[0], plot.Bottom - plot.Height * s[1],
                            plot.X + plot.Width * s[2], plot.Bottom - plot.Height * s[3], annotation, 1);
                }
            }
            Line(plot.X, plot.Y, plot.X, plot.Bottom, Axis, 0.75f);
            Line(plot.X, plot.Bottom, plot.Right, plot.Bottom, Axis, 0.75f);
            DrawDataLabels(plot, new Rect(plot.X, area.Y, plot.Width, plot.Bottom - area.Y));
        }
    }
}
