using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;

namespace Libretto.Pages;

public sealed class PageInfo
{
    public int Section, Number;
    public float X, Top, Width, Height;
    public bool FirstOfSection;
    public double LeftMargin, RightMargin;
    internal readonly List<(long Number, float Y, float Height, float Edge, bool RightToLeft)> LineNumbers = new();
    internal readonly List<(string Text, float Height)> Notes = new();
    internal float NoteHeight, RuleWidth;
    internal bool Beneath = true, HasNoteText;
    internal readonly Dictionary<bool, PageInfo> Margins = new();
    internal readonly List<Placement> Placements = new();
    internal readonly List<Decoration> Decorations = new();
    internal readonly List<FloatPlacement> Floats = new();
}

/// A picture set in the page, clear of the lines of text.
sealed class FloatPlacement
{
    public Picture Picture = null!;
    public Rect Rect;
    public bool Behind;
    public Paragraph Paragraph = null!;
    public int Offset;
}

/// Some of a paragraph's lines, where they fall among the pages.
sealed class Placement
{
    public ParagraphBox Box = null!;
    public int Page, FirstLine, LineCount;
    public bool RepeatedHeader;
    public float X, Top;

    public Rect? CellBounds;
    public Matrix3x2 Rotation = Matrix3x2.Identity;
    public Matrix3x2 TableRotation = Matrix3x2.Identity;

    public Vector2 Local(Vector2 point) =>
        CellBounds != null && Matrix3x2.Invert(Rotation, out var inverse) ? Vector2.Transform(point, inverse) : point;

    public float Bottom
    {
        get
        {
            var last = FirstLine + LineCount - 1;
            return Top + Box.LineTop[last] + Box.LineHeight[last] - Box.LineTop[FirstLine];
        }
    }
}

sealed class Decoration
{
    public Matrix3x2 Rotation = Matrix3x2.Identity;
    public Shading? Pattern;
    public BorderLine? Border;
    public bool Vertical;
    public Rect Rect;
    public Tone Tone;
}

/// Lays the document's blocks out in pages: a paragraph breaks between its lines and a table between its rows.
sealed class PageLayout
{
    public const float Gap = 20;
    const float PX = ParagraphBox.PX;
    const float TableAfter = 8 * PX;
    static readonly Tone DefaultBorder = new(Windows.UI.Color.FromArgb(255, 0, 0, 0), Windows.UI.Color.FromArgb(255, 200, 200, 200));

    public readonly List<PageInfo> Pages = new();
    public readonly Dictionary<Paragraph, List<Placement>> Placed = new();
    public float Width, Height;

    readonly DocModel doc;
    readonly ICanvasResourceCreator device;
    PageInfo page = null!;
    float areaTop, areaBottom, areaX, areaWidth, cursor, across;
    int columnIndex;
    bool repeatingHeader;
    /// Where text keeps clear of the floating pictures on the page being filled; `Across` keeps it from either side.
    readonly List<(Rect Rect, bool Across)> exclusions = new();
    readonly List<(Rect Rect, bool Overlap)> floatingTables = new();
    int section, numberedSection = -1, numberedPage = -1;
    long nextLine;
    readonly Dictionary<int, float> noteReserves = new();
    readonly Dictionary<int, int> sectionEnds = new();

    public PageLayout(DocModel doc, ICanvasResourceCreator device, float codeWidth)
    {
        this.doc = doc;
        this.device = device;
        if (doc.IsCode) LayoutCode(codeWidth);
        else
        {
            for (int pass = 0; ; pass++)
            {
                LayoutPages();
                var changed = doc.NoteSeries.Count > 0 && RenumberNotes();
                if (doc.Notes.Count > 0) changed |= PlaceNotes();
                if (!changed || pass >= 4) break;
                Pages.Clear();
                Placed.Clear();
                section = 0;
                numberedSection = numberedPage = -1;
                LayoutPages();
            }
        }
    }

    bool RenumberNotes()
    {
        var changes = new List<(Paragraph Paragraph, Run Run, string Label)>();
        var seen = new HashSet<Run>();
        foreach (var current in Pages)
        {
            var counters = new Dictionary<string, int>();
            foreach (var placement in current.Placements)
            {
                var paragraph = placement.Box.Paragraph;
                int offset = 0;
                foreach (var run in paragraph.Runs)
                {
                    int start = offset;
                    offset += run.Length;
                    if (run.Kind != RunKind.Token || run.NoteGroup is not string group || !doc.NoteSeries.TryGetValue(group, out var labels)) continue;
                    int line = placement.Box.LineOf(start);
                    if (line < placement.FirstLine || line >= placement.FirstLine + placement.LineCount || !seen.Add(run)) continue;
                    int index = counters.GetValueOrDefault(group);
                    counters[group] = index + 1;
                    if (index < labels.Length && run.Text != labels[index]) changes.Add((paragraph, run, labels[index]));
                }
            }
        }
        foreach (var (paragraph, run, label) in changes)
        {
            run.Text = run.TokenText = label;
            paragraph.Box = null;
        }
        return changes.Count > 0;
    }

    bool PlaceNotes()
    {
        var pending = new List<(int Page, string Kind, string Text, bool Beneath)>();
        var seen = new HashSet<string>();
        for (int index = 0; index < Pages.Count; index++)
        {
            var sheet = Pages[index];
            var setup = SectionAt(sheet.Section);
            foreach (var placement in sheet.Placements)
            {
                int offset = 0;
                foreach (var run in placement.Box.Paragraph.Runs)
                {
                    int start = offset;
                    offset += run.Length;
                    if (run.Kind != RunKind.Token || run.NoteKey is not string key || !doc.Notes.TryGetValue(key, out var body)) continue;
                    int line = placement.Box.LineOf(start);
                    if (line < placement.FirstLine || line >= placement.FirstLine + placement.LineCount || !seen.Add(key)) continue;
                    bool end = key.StartsWith("endnote:", StringComparison.Ordinal);
                    int target = !end ? index : setup.EndnotePosition == "sectEnd"
                        ? sectionEnds.GetValueOrDefault(sheet.Section, Pages.Count - 1) : Pages.Count - 1;
                    pending.Add((target, end ? "endnote" : "footnote", run.Text + " " + body, end || setup.FootnotePosition == "beneathText"));
                }
            }
        }
        using var format = new CanvasTextFormat { FontSize = 10 * PX, WordWrapping = CanvasWordWrapping.Wrap };
        bool changed = false;
        int current = 0;
        foreach (var note in pending.OrderBy(n => n.Page).ThenBy(n => n.Kind == "endnote"))
        {
            current = Math.Max(current, note.Page);
            int offset = 0;
            while (offset < note.Text.Length)
            {
                if (current >= Pages.Count)
                {
                    NewPage();
                    page.Number = Pages[^2].Number + 1;
                    Height = page.Top + page.Height + Gap;
                }
                var sheet = Pages[current];
                var setup = SectionAt(sheet.Section);
                float width = Math.Max(48, (float)(setup.Width - setup.Left - setup.Right) * PX);
                float limit = (float)(setup.Height - setup.Top - setup.Bottom) * PX * 0.6f;
                if (sheet.NoteHeight == 0)
                {
                    bool continued = current > note.Page;
                    string key = note.Kind + (continued ? "Continued" : "");
                    var separator = doc.NoteSeparators.GetValueOrDefault(key, (Rule: true, Text: ""));
                    if (separator.Rule) sheet.RuleWidth = continued ? width : width / 3;
                    sheet.NoteHeight = 12 * PX;
                    if (separator.Text.Length > 0)
                    {
                        using var label = new CanvasTextLayout(device, separator.Text, format, width, 0);
                        float space = label.LineMetrics.Sum(m => m.Height);
                        sheet.Notes.Add((separator.Text, space));
                        sheet.NoteHeight += space;
                    }
                }
                using var layout = new CanvasTextLayout(device, note.Text[offset..], format, width, 0);
                int length = 0;
                float height = 0;
                foreach (var metric in layout.LineMetrics)
                {
                    if (height + sheet.NoteHeight + metric.Height > limit && (length > 0 || sheet.HasNoteText)) break;
                    length += metric.CharacterCount;
                    height += metric.Height;
                }
                if (length == 0 && height == 0 && sheet.HasNoteText) { current++; continue; }
                if (length == 0) length = note.Text.Length - offset;
                sheet.Notes.Add((note.Text.Substring(offset, length), height));
                sheet.HasNoteText = true;
                sheet.NoteHeight += height;
                sheet.Beneath &= note.Beneath;
                if (sheet.NoteHeight > noteReserves.GetValueOrDefault(current))
                {
                    noteReserves[current] = sheet.NoteHeight;
                    changed = true;
                }
                offset += length;
                if (offset < note.Text.Length) current++;
            }
        }
        return changed;
    }

    Section SectionAt(int index) => doc.Sections.Count == 0 ? new Section() : doc.Sections[Math.Min(index, doc.Sections.Count - 1)];

    void NewPage()
    {
        var setup = SectionAt(section);
        var top = Pages.Count == 0 ? Gap : page.Top + page.Height + Gap;
        var first = Pages.Count == 0 || page.Section != Math.Min(section, Math.Max(0, doc.Sections.Count - 1));
        var mirror = setup.MirrorMargins && Pages.Count % 2 == 1;
        page = new PageInfo
        {
            LeftMargin = mirror ? setup.Right : setup.Left, RightMargin = mirror ? setup.Left : setup.Right,
            Section = Math.Min(section, Math.Max(0, doc.Sections.Count - 1)), Top = top,
            Width = (float)setup.Width * PX, Height = (float)setup.Height * PX, FirstOfSection = first,
        };
        page.X = (Width - page.Width) / 2;
        Pages.Add(page);
        areaTop = top + (float)setup.Top * PX;
        areaBottom = top + (float)(setup.Height - setup.Bottom) * PX - noteReserves.GetValueOrDefault(Pages.Count - 1);
        SetColumn(0);
        if (fixedPictures.Remove(Pages.Count - 1, out var pictures))
            foreach (var (paragraph, offset) in pictures)
                PlaceFloat(paragraph, offset, cursor, false, areaX, areaWidth, true);
    }

    void NextColumn()
    {
        if (columnIndex + 1 < SectionAt(section).Columns.Length) SetColumn(columnIndex + 1);
        else NewPage();
    }

    void SetColumn(int index)
    {
        var setup = SectionAt(section);
        columnIndex = index;
        areaX = page.X + (float)page.LeftMargin * PX;
        areaWidth = Math.Max(48, (float)(setup.Width - setup.Left - setup.Right) * PX);
        if (setup.Columns.Length > index)
        {
            areaX += setup.Columns[index].X * PX;
            areaWidth = setup.Columns[index].Width * PX;
        }
        cursor = areaTop;
        across = 0;
        exclusions.Clear();
        floatingTables.Clear();
    }

    static Block DisplayBlock(Block block) => block is Preserved { ShownTable: { } table } ? table : block;

    readonly Dictionary<int, List<(Paragraph Paragraph, int Offset)>> fixedPictures = new();

    void LayoutPages()
    {
        fixedPictures.Clear();
        foreach (var paragraph in doc.Blocks.OfType<Paragraph>())
        {
            var offset = 0;
            foreach (var run in paragraph.Runs)
            {
                if (run.Picture is { Floats: true, FixedPage: int target })
                {
                    if (!fixedPictures.TryGetValue(target, out var pictures)) fixedPictures[target] = pictures = new();
                    pictures.Add((paragraph, offset));
                }
                offset += run.Length;
            }
        }
        Width = doc.Sections.Count == 0 ? 612 * PX : (float)doc.Sections.Max(setup => setup.Width) * PX;
        NewPage();
        for (var index = 0; index < doc.Blocks.Count; index++)
        {
            var block = doc.Blocks[index];
            var isLast = index == doc.Blocks.Count - 1;
            switch (DisplayBlock(block))
            {
                case Paragraph paragraph:
                    bool nearSavedBreak = paragraph.RenderedPage == Pages.Count && SectionAt(section).Columns.Length <= 1
                        && areaBottom - cursor <= Math.Min(72 * PX, (areaBottom - areaTop) * 0.1f);
                    if ((paragraph.PageBreakBefore || nearSavedBreak) && (cursor > areaTop || columnIndex > 0)) NewPage();
                    for (var i = 0; i + 1 < paragraph.Runs.Count; i++)
                    {
                        if (paragraph.Runs[i].Kind == RunKind.Page) NewPage();
                        else if (paragraph.Runs[i].Kind == RunKind.Column) NextColumn();
                        else break;
                    }
                    if (SectionAt(section).TextDirection is { } direction && !paragraph.Runs.Any(r => r.Picture?.Floats == true))
                        FlowVertical(paragraph, direction);
                    else
                    {
                        across = 0;
                        var box = Ensure(paragraph, areaWidth);
                        var flowed = false;
                        if (paragraph.KeepNext && !isLast && cursor > areaTop && box.Height < (areaBottom - areaTop) / 2)
                        {
                            var following = doc.Blocks[index + 1] is Paragraph next ? Ensure(next, areaWidth) : null;
                            var needed = box.Height + (following != null ? following.Before + following.LineHeight[0] : 24);
                            if (cursor + needed > areaBottom + 0.5f)
                            {
                                NextColumn();
                                flowed = true;
                            }
                        }
                        Flow(Ensure(paragraph, areaWidth), flowed);
                    }
                    if (paragraph.SectionBreak != null)
                    {
                        sectionEnds[section] = Pages.Count - 1;
                        section++;
                        if (!isLast && (SectionAt(section).Start != "continuous" || SectionAt(section).TextDirection != SectionAt(section - 1).TextDirection)) NewPage();
                        else if (!isLast && (SectionAt(section - 1).Columns.Length > 1 || SectionAt(section).Columns.Length > 1))
                        {
                            areaTop = Math.Max(cursor, page.Placements.Select(p => (float)p.Bottom).DefaultIfEmpty(areaTop).Max());
                            SetColumn(0);
                        }
                    }
                    else if (!isLast && paragraph.Runs.LastOrDefault()?.Kind == RunKind.Column) NextColumn();
                    else if (paragraph.EndsInPageBreak && !isLast)
                    {
                        NewPage();
                    }
                    break;
                case Table table:
                    across = 0;
                    FlowTable(table);
                    break;
                case Preserved preserved:
                    across = 0;
                    preserved.Shown.Container = block.Container;
                    Flow(Ensure(preserved.Shown, areaWidth));
                    break;
            }
        }
        foreach (var pictures in fixedPictures.Values)
            foreach (var (paragraph, offset) in pictures)
                PlaceFloat(paragraph, offset, cursor, false, areaX, areaWidth, false);
        Height = page.Top + page.Height + Gap;
        var counted = 0;
        for (var index = 0; index < Pages.Count; index++)
        {
            var floats = Pages[index].Floats;
            if (floats.Count > 1)
            {
                var ordered = floats.OrderBy(f => f.Picture.StackingOrder).ToArray();
                floats.Clear();
                floats.AddRange(ordered);
            }
            var setup = SectionAt(Pages[index].Section);
            if (setup.VerticalAlignment != null) AlignPage(Pages[index], setup, noteReserves.GetValueOrDefault(index));
            var start = setup.NumberStart;
            counted = Pages[index].FirstOfSection && start != null ? start.Value : counted + 1;
            Pages[index].Number = counted;
        }
    }

    static void AlignPage(PageInfo page, Section setup, float reserve)
    {
        if (page.Placements.Count == 0) return;
        var bottom = page.Placements.Max(p => (float)(p.CellBounds?.Bottom ?? p.Bottom));
        foreach (var decoration in page.Decorations) bottom = Math.Max(bottom, (float)decoration.Rect.Bottom);
        var extra = page.Top + page.Height - (float)setup.Bottom * PX - bottom - reserve;
        if (extra <= 0) return;
        var distribute = setup.VerticalAlignment == "both" && page.Decorations.Count == 0
            && page.Placements.All(p => p.Box.Paragraph.Cell == null);
        var tops = distribute ? page.Placements.Select(p => p.Top).Distinct().Order().ToArray() : [];
        float Shift(float y) => setup.VerticalAlignment switch
        {
            "center" => extra / 2,
            "bottom" => extra,
            "both" when tops.Length > 1 => extra * Math.Max(0, Array.BinarySearch(tops, y)) / (tops.Length - 1),
            _ => 0,
        };
        foreach (var item in page.Floats)
        {
            if (item.Picture.VerticalAnchor is not (null or "paragraph")) continue;
            var anchor = page.Placements.FirstOrDefault(p => p.Box.Paragraph == item.Paragraph);
            if (anchor != null) item.Rect.Y += Shift(anchor.Top);
        }
        foreach (var placement in page.Placements)
        {
            if (placement.CellBounds is { } cell)
            {
                cell.Y += Shift(0);
                placement.CellBounds = cell;
                placement.Rotation *= Matrix3x2.CreateTranslation(0, Shift(0));
            }
            else placement.Top += Shift(placement.Top);
        }
        foreach (var decoration in page.Decorations) decoration.Rect.Y += Shift(0);
        for (var i = 0; i < page.LineNumbers.Count; i++)
        {
            var mark = page.LineNumbers[i];
            page.LineNumbers[i] = (mark.Number, mark.Y + Shift(mark.Y), mark.Height, mark.Edge, mark.RightToLeft);
        }
    }

    void LayoutCode(float width)
    {
        const float gutter = 56, margin = 16;
        Width = width;
        page = new PageInfo { Width = width, X = 0, Top = 0 };
        Pages.Add(page);
        areaX = gutter;
        areaWidth = Math.Max(120, width - gutter - margin);
        areaBottom = float.MaxValue;
        cursor = 8;
        foreach (var block in doc.Blocks)
        {
            if (block is not Paragraph paragraph) continue;
            var box = Ensure(paragraph, areaWidth);
            Place(box, 0, box.LineCount, areaX, cursor);
            cursor += box.Height;
        }
        Height = cursor + 8;
        page.Height = Height;
    }

    internal static Matrix3x2 VerticalLine(string direction, float left, float top, float width, float height) =>
        direction == "btLr" ? new Matrix3x2(0, -1, 1, 0, left, top + height) : new Matrix3x2(0, 1, -1, 0, left + width, top);

    void FlowVertical(Paragraph paragraph, string direction)
    {
        if (across == 0 && cursor > areaTop) NextColumn();
        var extent = Math.Max(24, areaBottom - areaTop);
        var box = Ensure(paragraph, extent);
        box.WritingDirection = direction;
        for (var line = 0; line < box.LineCount; line++)
        {
            var before = line == 0 ? box.Before : 0;
            var breadth = box.LineHeight[line];
            if (across > 0 && across + before + breadth > areaWidth + 0.5f) NextColumn();
            across += before;
            var left = areaX + (direction is "btLr" or "tbLrV" ? across : areaWidth - across - breadth);
            Place(box, line, 1, 0, 0);
            var item = page.Placements[^1];
            item.Rotation = VerticalLine(direction, left, areaTop, breadth, extent);
            item.CellBounds = new Rect(left, areaTop, breadth, extent);
            across += breadth;
        }
        across += box.After;
        cursor = areaBottom;
    }

    ParagraphBox Ensure(Paragraph paragraph, float width)
    {
        if (paragraph.Box == null || Math.Abs(paragraph.Box.Width - width) > 0.5f) paragraph.Box = new ParagraphBox(paragraph, doc, width, device);
        paragraph.Box.WritingDirection = null;
        return paragraph.Box;
    }

    void Place(ParagraphBox box, int firstLine, int lineCount, float x, float top)
    {
        var placement = new Placement { Box = box, Page = Pages.Count - 1, FirstLine = firstLine, LineCount = lineCount, X = x, Top = top };
        page.Placements.Add(placement);
        if (repeatingHeader)
        {
            placement.RepeatedHeader = true;
            return;
        }
        if (!Placed.TryGetValue(box.Paragraph, out var list)) Placed[box.Paragraph] = list = new List<Placement>(1);
        list.Add(placement);
        if (doc.IsCode || box.WritingDirection != null || box.Paragraph.Cell != null || !ReferenceEquals(box.Paragraph.Container, doc.Blocks)) return;
        var numbering = SectionAt(section).Numbering;
        if (numbering == null)
        {
            numberedSection = -1;
            return;
        }
        if (numberedSection < 0 || (section != numberedSection && numbering.Restart != "continuous")
            || (placement.Page != numberedPage && numbering.Restart == "newPage")) nextLine = numbering.Start;
        numberedPage = placement.Page;
        numberedSection = section;
        if (box.Paragraph.SuppressLineNumbers) return;
        for (int i = firstLine; i < firstLine + lineCount; i++)
        {
            if (i > firstLine && box.LineTop[i] == box.LineTop[i - 1]) continue;
            if (nextLine % numbering.Step == 0)
            {
                var rtl = SectionAt(section).RightToLeft;
                var edge = rtl ? areaX + areaWidth + numbering.Distance * PX : areaX - numbering.Distance * PX;
                page.LineNumbers.Add((nextLine, top + box.LineTop[i] - box.LineTop[firstLine], box.LineHeight[i], edge, rtl));
            }
            nextLine++;
        }
    }

    static bool MakesRoom(Picture picture) => picture.Wrap == "topAndBottom" && picture.VerticalAnchor is null or "paragraph";

    /// Sets a paragraph's floating picture in the page, the paragraph's text starting at `y`.
    void PlaceFloat(Paragraph paragraph, int offset, float y, bool reserved, float x, float width, bool excludes)
    {
        var picture = paragraph.Runs[paragraph.Locate(offset, true).Index].Picture!;
        var size = new Size(picture.Width * PX, picture.Height * PX);
        if (size.Width > page.Width)
        {
            size.Height *= page.Width / size.Width;
            size.Width = page.Width;
        }
        var kept = ShapePainter.Past(picture, false);
        var origin = picture.FromPage ? page.X : x;
        var span = picture.FromPage ? page.Width : width;
        var left = picture.Align switch
        {
            "center" => origin + (span - size.Width) / 2,
            "right" => origin + span - size.Width,
            "left" or "both" => origin,
            _ => origin + picture.OffsetX * PX,
        };
        var top = picture.VerticalAnchor switch
        {
            "margin" => areaTop + picture.OffsetY * PX,
            "page" => page.Top + picture.OffsetY * PX,
            _ => reserved ? y + kept.Top * PX : y + picture.OffsetY * PX,
        };
        var placed = new Rect(left, top, size.Width, size.Height);
        foreach (var prior in page.Floats.Where(f => !picture.AllowsOverlap || !f.Picture.AllowsOverlap).OrderBy(f => f.Rect.Top))
        {
            if (prior.Rect.Left < placed.Right && placed.Left < prior.Rect.Right && prior.Rect.Top < placed.Bottom
                && placed.Top < prior.Rect.Bottom && prior.Rect.Bottom + placed.Height <= areaBottom)
                placed.Y = prior.Rect.Bottom;
        }
        page.Floats.Add(new FloatPlacement { Picture = picture, Rect = placed, Behind = picture.Wrap == "behindText", Paragraph = paragraph, Offset = offset });
        if (!excludes) return;
        var frame = new Rect(placed.X - kept.Left * PX, placed.Y - kept.Top * PX, placed.Width + (kept.Left + kept.Right) * PX, placed.Height + (kept.Top + kept.Bottom) * PX);
        double above = picture.Distances[0] * PX, below = picture.Distances[1] * PX, before = picture.Distances[2] * PX, after = picture.Distances[3] * PX;
        // Text kept to one side leaves the other bare, out to the edge of the text.
        (double From, double To) Sided(double from, double to)
        {
            if (picture.Side is not ("left" or "right" or "largest")) return (from, to);
            var keepsLeft = picture.Side == "left" || (picture.Side == "largest" && frame.X - before - x >= x + width - frame.Right - after);
            return keepsLeft ? (from, Math.Max(to, x + width + 1)) : (Math.Min(from, x - 1), to);
        }
        switch (picture.Wrap)
        {
            case "tight" or "through" when picture.Bands is { Length: > 0 } bands:
                // Line by line, clear of where the outline crosses it. A sliver too narrow for words is left empty.
                double unitX = frame.Width / Math.Max(picture.Width, 0.01), unitY = frame.Height / Math.Max(picture.Height, 0.01);
                foreach (var band in bands)
                {
                    double from = frame.X + band[0] * unitX, to = frame.X + band[2] * unitX;
                    if (from - x < 72 * PX) from = x - 1;
                    if (x + width - to < 72 * PX) to = x + width + 1;
                    (from, to) = Sided(from, to);
                    exclusions.Add((new Rect(from, frame.Y + band[1] * unitY, Math.Max(0, to - from), Math.Max(0, (band[3] - band[1]) * unitY)), false));
                }
                break;
            case "square" or "tight" or "through":
                var (left0, right0) = Sided(frame.X - before, frame.Right + after);
                exclusions.Add((new Rect(left0, frame.Y - above, right0 - left0, frame.Height + above + below), false));
                break;
            case "topAndBottom" when !reserved:
                exclusions.Add((new Rect(x - 1, frame.Y - above, width + 2, frame.Height + above + below), true));
                break;
        }
    }

    internal static int LinesToKeep(Paragraph paragraph, int remaining, int fit, bool canMove)
    {
        if (fit >= remaining) return fit;
        if (canMove && paragraph.KeepLines) return 0;
        if (!paragraph.WidowControl) return fit;
        if (canMove && (fit < 2 || remaining == 3)) return 0;
        return remaining - fit == 1 && fit > 2 ? fit - 1 : fit;
    }

    void Flow(ParagraphBox box, bool flowed = false)
    {
        var floats = new List<(Picture Picture, int Offset)>();
        var at = 0;
        foreach (var run in box.Paragraph.Runs)
        {
            if (run.Picture is { Floats: true, FixedPage: null } floating) floats.Add((floating, at));
            at += run.Length;
        }
        var fresh = cursor <= areaTop + 0.5f;
        var y = cursor + (flowed ? 0 : box.Before);
        var floatsBefore = page.Floats.Count;
        var exclusionsBefore = exclusions.Count;
        if (floats.Count > 0)
        {
            // A picture kept above and below text, down from its paragraph: the paragraph's first line makes room for it.
            var reserve = 0f;
            foreach (var (picture, _) in floats)
            {
                if (!MakesRoom(picture)) continue;
                var kept = ShapePainter.Past(picture, false);
                reserve = Math.Max(reserve, (float)(picture.OffsetY + kept.Top + picture.Height + kept.Bottom + picture.Distances[1]) * PX);
            }
            foreach (var (picture, offset) in floats) PlaceFloat(box.Paragraph, offset, y, MakesRoom(picture), areaX, areaWidth, true);
            if (reserve > 0) exclusions.Add((new Rect(areaX - 1, y, areaWidth + 2, reserve), true));
        }
        var bands = new List<Band>();
        foreach (var (rect, _) in exclusions)
        {
            if (rect.Bottom <= y) continue;
            bands.Add(new Band((float)rect.Y - y, (float)rect.Bottom - y, (float)rect.X - areaX, (float)rect.Right - areaX));
        }
        box.Wrap(bands.ToArray());

        var line = 0;
        var count = box.LineCount;
        var origin = y;
        int[] ColumnBreaks() => box.Spans.Where(s => s.Run.Kind == RunKind.Column && s.Start > box.Prefix)
            .Select(s => box.LineOf(s.Start + 1 - box.Prefix)).Where(n => n > 0).ToArray();
        var breaks = ColumnBreaks();
        void ContinueFlow()
        {
            NextColumn();
            fresh = true;
            var boundary = box.LineTop[line];
            origin = areaTop - boundary;
            if (!page.Floats.Any(f => f.Picture.FixedPage != null) || exclusions.Count == 0) return;
            foreach (var (rect, _) in exclusions)
            {
                if (rect.Bottom <= areaTop) continue;
                bands.Add(new Band(Math.Max(boundary, (float)rect.Top - origin), (float)rect.Bottom - origin,
                    (float)rect.Left - areaX, (float)rect.Right - areaX));
            }
            box.Wrap(bands.ToArray());
            count = box.LineCount;
            breaks = ColumnBreaks();
        }
        while (line < count)
        {
            var limit = breaks.FirstOrDefault(n => n > line, count);
            var fit = 0;
            while (line + fit < limit && origin + box.LineTop[line + fit] + box.LineHeight[line + fit] <= areaBottom + 0.5f) fit++;
            while (fit > 0 && line + fit < count && box.LineTop[line + fit] == box.LineTop[line + fit - 1]) fit--;
            fit = LinesToKeep(box.Paragraph, limit - line, fit, line == 0 && !fresh);
            if (fit == 0)
            {
                if (fresh) fit = 1;
                else if (line == 0)
                {
                    // The whole paragraph starts the next page, its pictures with it.
                    page.Floats.RemoveRange(floatsBefore, page.Floats.Count - floatsBefore);
                    exclusions.RemoveRange(exclusionsBefore, exclusions.Count - exclusionsBefore);
                    NextColumn();
                    Flow(Ensure(box.Paragraph, areaWidth), true);
                    return;
                }
                else
                {
                    ContinueFlow();
                    continue;
                }
            }
            var look = box.Paragraph.Look;
            var shift = box.Paragraph.MirrorIndents && Pages.Count % 2 == 0 ? (float)(look.Right - look.Left) * PX : 0;
            if (SectionAt(section).VerticalAlignment == "both")
            {
                for (int i = line; i < line + fit; i++) Place(box, i, 1, areaX + shift, origin + box.LineTop[i]);
            }
            else Place(box, line, fit, areaX + shift, origin + box.LineTop[line]);
            line += fit;
            if (line < count)
            {
                ContinueFlow();
            }
        }
        cursor = origin + box.TextHeight + box.After;
    }

    sealed class TableShape
    {
        public float[] Columns = [];
        public float[] RowHeights = [];
        public float[] Gaps = [];
        public Dictionary<TableCell, float> ContentHeights = new();
        public Dictionary<TableCell, float> LineWidths = new();
        public float Width;
    }

    static bool Rotated(TableCell cell) => cell.Direction is "up" or "down"
        && cell.Blocks.Count > 0 && cell.Blocks.All(block => block is Paragraph p && p.Runs.All(run => run.Picture == null));

    internal static void FitColumns(float[] widths, float[] minima, float available)
    {
        var required = minima.Sum();
        var target = Math.Min(available, Math.Max(required, widths.Sum()));
        var spare = widths.Select((width, i) => Math.Max(0, width - minima[i])).ToArray();
        var total = spare.Sum();
        for (int i = 0; i < widths.Length; i++)
            widths[i] = required >= target ? minima[i] * target / required : minima[i] + spare[i] * (target - required) / total;
    }

    void AutoFit(Table table, float[] widths, float available)
    {
        var minima = Enumerable.Repeat(PX, widths.Length).ToArray();
        foreach (var row in table.Rows)
        {
            var column = 0;
            foreach (var cell in row.Cells)
            {
                var first = column;
                column += cell.Span;
                if (cell.Merge == "c" || cell.FitText || cell.Direction != null) continue;
                foreach (var paragraph in cell.Blocks.OfType<Paragraph>())
                {
                    var box = Ensure(paragraph, cell.NoWrap ? 100000 : available);
                    var length = box.Segments.Select(s => cell.NoWrap ? (float)s.Layout.LayoutBounds.Width : s.Layout.GetMinimumLineLength()).DefaultIfEmpty().Max();
                    var padding = cell.Padding[1] + cell.Padding[3] + row.Spacing + (float)Math.Max(0, paragraph.Look.Right) + 1;
                    var share = (length + box.TextX + padding * PX) / cell.Span;
                    for (var i = first; i < column; i++) minima[i] = Math.Max(minima[i], share);
                }
            }
        }
        FitColumns(widths, minima, available);
    }

    TableShape Measure(Table table, float available)
    {
        if (table.PageX != null) available = (float)table.Columns.Sum() * PX;
        var shape = new TableShape();
        var count = Math.Max(table.Columns.Length, table.Rows.Count == 0 ? 0 : table.Rows.Max(row => row.Cells.Sum(cell => cell.Span)));
        shape.Columns = new float[count];
        for (var index = 0; index < count; index++) shape.Columns[index] = index < table.Columns.Length ? (float)table.Columns[index] * PX : 72 * PX;
        if (table.AutoFit) AutoFit(table, shape.Columns, available);
        var total = shape.Columns.Sum();
        if (total > available && total > 0)
        {
            for (var index = 0; index < count; index++) shape.Columns[index] *= available / total;
            total = available;
        }
        shape.Width = total;
        shape.RowHeights = new float[table.Rows.Count];
        var maxGap = count == 0 ? 0 : Math.Max(0, shape.Columns.Min() - 1);
        shape.Gaps = table.Rows.Select(row => Math.Min(maxGap, row.Spacing * PX)).ToArray();
        for (var rowIndex = 0; rowIndex < table.Rows.Count; rowIndex++)
        {
            var row = table.Rows[rowIndex];
            float height = 0;
            var column = 0;
            foreach (var cell in row.Cells)
            {
                var width = CellWidth(shape, column, cell.Span) - shape.Gaps[rowIndex];
                column += cell.Span;
                if (cell.Merge == "c") continue;
                var pad = cell.Padding;
                var inner = Math.Max(24, width - (pad[1] + pad[3]) * PX);
                float measured;
                if (Rotated(cell))
                {
                    var limit = Math.Max(24, areaBottom - areaTop - (pad[0] + pad[2]) * PX);
                    measured = cell.Blocks.Cast<Paragraph>().Max(p =>
                    {
                        var box = Ensure(p, limit);
                        return box.TextX + (float)box.Segments.Max(s => s.Layout.LayoutBounds.Width) + 1;
                    });
                    measured = Math.Clamp(MathF.Ceiling(measured), 24, limit);
                }
                else
                {
                    if ((cell.NoWrap || cell.FitText) && cell.Blocks.Count > 0
                        && cell.Blocks.All(block => block is Paragraph p && p.Runs.All(run => run.Picture == null)))
                    {
                        var natural = cell.Blocks.Cast<Paragraph>().Max(p =>
                        {
                            var box = Ensure(p, 100000);
                            return box.TextX + (float)box.Segments.Max(s => s.Layout.LayoutBounds.Width)
                                + (float)Math.Max(0, p.Look.Right) * PX + 1;
                        });
                        if (natural > inner) shape.LineWidths[cell] = inner = MathF.Ceiling(natural);
                    }
                    measured = MathF.Ceiling(MeasureBlocks(cell.Blocks, inner));
                }
                shape.ContentHeights[cell] = measured;
                height = Math.Max(height, measured + (pad[0] + pad[2]) * PX);
            }
            height += shape.Gaps[rowIndex];
            if (row.Height is { } minimum) height = Math.Max(height, (float)minimum * PX);
            if (row.ExactHeight is { } exact) height = (float)exact * PX;
            shape.RowHeights[rowIndex] = Math.Max(height, row.ExactHeight == null ? 14 * PX : 1) + (rowIndex == table.Rows.Count - 1 ? PX : 0);
        }
        return shape;
    }

    static float CellWidth(TableShape shape, int column, int span)
    {
        float width = 0;
        for (var index = column; index < Math.Min(shape.Columns.Length, column + span); index++) width += shape.Columns[index];
        return width;
    }

    float MeasureBlocks(List<Block> blocks, float width)
    {
        float height = 0, floor = 0;
        foreach (var block in blocks)
        {
            switch (DisplayBlock(block))
            {
                case Paragraph paragraph:
                    var box = Ensure(paragraph, width);
                    // A floating picture set down from its paragraph: the cell is tall enough to hold it.
                    foreach (var run in paragraph.Runs)
                    {
                        if (run.Picture is { Floats: true, VerticalAnchor: null or "paragraph" } picture) floor = Math.Max(floor, height + box.Before + (float)(picture.OffsetY + picture.Height) * PX);
                    }
                    height += box.Height;
                    break;
                case Preserved preserved: height += Ensure(preserved.Shown, width).Height; break;
                case Table table: height += Measure(table, width).RowHeights.Sum(); break;
            }
        }
        return Math.Max(height, floor);
    }

    float TableX(Table table, TableShape shape, float x, float available) => table.Align switch
    {
        _ when table.PageX is double offset => x + (float)offset * PX,
        "center" => x + Math.Max(0, available - shape.Width) / 2,
        "right" => x + Math.Max(0, available - shape.Width - (float)table.Indent * PX),
        _ => x + (float)table.Indent * PX,
    };

    internal static float RequiredHeight(float[] heights, int index, int count, float capacity)
    {
        var height = heights[index];
        for (var i = 1; i < count && index + i < heights.Length; i++) height += heights[index + i];
        return height <= capacity ? height : heights[index];
    }

    bool FloatTable(Table table, TableShape shape, TablePosition anchor)
    {
        float height = shape.RowHeights.Sum();
        if (height > areaBottom - areaTop || SectionAt(section).TextDirection != null) return false;
        var (x, y) = anchor.Origin(page.X, page.Top, page.Width, page.Height, areaX, areaTop, areaWidth, areaBottom,
            cursor, shape.Width, height, Pages.Count % 2 == 0);
        foreach (var (prior, overlap) in floatingTables)
        {
            if (anchor.Overlap && overlap) continue;
            if (x < prior.Right && x + shape.Width > prior.X && y < prior.Bottom && y + height > prior.Y) y = (float)prior.Bottom;
        }
        if (y < page.Top || y + height > page.Top + page.Height || x < page.X || x + shape.Width > page.X + page.Width + 0.5f) return false;
        var gaps = anchor.Gaps;
        var angle = anchor.Rotation * MathF.PI / 180;
        var center = new Vector2(x + shape.Width / 2, y + height / 2);
        var rotatedWidth = Math.Abs(MathF.Cos(angle)) * shape.Width + Math.Abs(MathF.Sin(angle)) * height;
        var rotatedHeight = Math.Abs(MathF.Sin(angle)) * shape.Width + Math.Abs(MathF.Cos(angle)) * height;
        var exclusion = new Rect(center.X - rotatedWidth / 2 - gaps[2] * PX, center.Y - rotatedHeight / 2 - gaps[0] * PX,
            rotatedWidth + (gaps[2] + gaps[3]) * PX, rotatedHeight + (gaps[0] + gaps[1]) * PX);
        var first = page.Placements.Count;
        var decoration = page.Decorations.Count;
        exclusions.Add((exclusion, false));
        floatingTables.Add((exclusion, anchor.Overlap));
        for (var row = 0; row < table.Rows.Count; row++)
        {
            PlaceRow(table, shape, row, x, y);
            y += shape.RowHeights[row];
        }
        if (angle != 0)
        {
            var turn = Matrix3x2.CreateRotation(angle, center);
            for (int i = first; i < page.Placements.Count; i++)
            {
                page.Placements[i].Rotation *= turn;
                page.Placements[i].TableRotation = turn;
            }
            for (int i = decoration; i < page.Decorations.Count; i++) page.Decorations[i].Rotation = turn;
        }
        return true;
    }

    void FlowTable(Table table)
    {
        var columns = SectionAt(section).Columns;
        var width = columns.Length > 1 ? columns.Min(c => c.Width) * PX : areaWidth;
        var shape = Measure(table, width);
        if (table.Position is { } anchor && FloatTable(table, shape, anchor)) return;
        foreach (var (prior, _) in floatingTables)
            if (prior.Bottom > cursor && prior.Y < cursor + shape.RowHeights.Sum()) cursor = (float)prior.Bottom;
        int headers = table.Rows.TakeWhile(row => row.Header).Count();
        float headerHeight = shape.RowHeights.Take(headers).Sum();
        if (headers > 0 && headers < table.Rows.Count && cursor > areaTop &&
            headerHeight + shape.RowHeights[headers] <= areaBottom - areaTop &&
            cursor + headerHeight + shape.RowHeights[headers] > areaBottom + 0.5f) NextColumn();

        for (var rowIndex = 0; rowIndex < table.Rows.Count; rowIndex++)
        {
            void Advance(float needed)
            {
                var previous = page;
                NextColumn();
                if (previous == page || headers == 0 || rowIndex < headers ||
                    headerHeight + needed > areaBottom - areaTop + 0.5f) return;
                repeatingHeader = true;
                for (int h = 0; h < headers; h++)
                {
                    PlaceRow(table, shape, h, TableX(table, shape, areaX, areaWidth), cursor);
                    cursor += shape.RowHeights[h];
                }
                repeatingHeader = false;
            }

            var height = shape.RowHeights[rowIndex];
            var required = RequiredHeight(shape.RowHeights, rowIndex, table.Rows[rowIndex].KeepRows, areaBottom - areaTop);
            if (table.Rows[rowIndex].KeepGroup > 1)
            {
                var room = areaBottom - areaTop - (rowIndex >= headers ? headerHeight : 0);
                required = Math.Max(required, RequiredHeight(shape.RowHeights, rowIndex, table.Rows[rowIndex].KeepGroup, room));
            }
            if (cursor + required > areaBottom + 0.5f && cursor > areaTop)
            {
                var row = table.Rows[rowIndex];
                if (required == height && !row.CannotSplit && !row.Header && row.KeepRows == 1 && row.Height == null &&
                    row.Cells.All(cell => cell.Vertical is not ("center" or "bottom") &&
                        !cell.Blocks.OfType<Paragraph>().Any(p => p.KeepNext || p.KeepLines)) &&
                    FlowTallRow(table, shape, rowIndex, Advance)) continue;
                Advance(required);
            }
            if (height > areaBottom - areaTop && FlowTallRow(table, shape, rowIndex, Advance)) continue;
            PlaceRow(table, shape, rowIndex, TableX(table, shape, areaX, areaWidth), cursor);
            cursor += height;
        }
        cursor += TableAfter;
    }

    bool FlowTallRow(Table table, TableShape shape, int rowIndex, Action<float> advance)
    {
        var row = table.Rows[rowIndex];
        if (row.ExactHeight != null || row.Cells.Any(cell => cell.Merge != null || cell.RowSpan > 1 ||
            Rotated(cell) || shape.LineWidths.ContainsKey(cell) || cell.Blocks.Any(block =>
                block is not Table && (block is not Paragraph paragraph || paragraph.Runs.Any(run => run.Picture is { Floats: true }))))) return false;

        var gap = shape.Gaps[rowIndex];
        var cells = new List<(TableCell Cell, float X, Queue<(ParagraphBox? Text, Table? Nested, float Height, float Width)> Boxes)>();
        int column = 0;
        float offset = gap / 2;
        foreach (var cell in row.Cells)
        {
            var width = CellWidth(shape, column, cell.Span) - gap;
            var inner = Math.Max(24, width - (cell.Padding[1] + cell.Padding[3]) * PX);
            var boxes = new Queue<(ParagraphBox?, Table?, float, float)>();
            foreach (var block in cell.Blocks)
            {
                if (block is Table nested)
                {
                    var extent = Measure(nested, inner).RowHeights.Sum();
                    if (extent + gap + (cell.Padding[0] + cell.Padding[2]) * PX > areaBottom - areaTop) return false;
                    boxes.Enqueue((null, nested, extent, inner));
                    continue;
                }
                var box = Ensure((Paragraph)block, inner);
                box.Wrap([]);
                boxes.Enqueue((box, null, 0, inner));
            }
            cells.Add((cell, table.CellOffset(shape.Width, offset, width) + cell.Padding[3] * PX, boxes));
            column += cell.Span;
            offset += width + gap;
        }
        if (cells.All(cell => cell.Boxes.Count == 0)) return false;
        if (cursor > areaTop)
        {
            var fits = false;
            foreach (var (cell, _, boxes) in cells)
            {
                if (!boxes.TryPeek(out var item) || item.Text?.LineCount == 0) continue;
                var available = areaBottom - cursor - gap - (cell.Padding[0] + cell.Padding[2]) * PX;
                var first = item.Text is { } box ? box.Before + box.LineHeight[0] : item.Height;
                if (first > available + 0.5f) return false;
                fits = true;
            }
            if (!fits) return false;
        }
        var starts = new int[cells.Count];
        while (true)
        {
            var x = TableX(table, shape, areaX, areaWidth);
            float height = 0;
            List<(Table Table, float X, float Y, float Width)>? nestedTables = null;
            for (int i = 0; i < cells.Count; i++)
            {
                var (cell, left, boxes) = cells[i];
                var top = cursor + gap / 2 + cell.Padding[0] * PX;
                var bottom = areaBottom - gap / 2 - cell.Padding[2] * PX;
                var placed = false;
                while (boxes.TryPeek(out var item))
                {
                    if (item.Nested is { } nested)
                    {
                        if (placed && top + item.Height > bottom + 0.5f) break;
                        (nestedTables ??= []).Add((nested, x + left, top, item.Width));
                        top += item.Height;
                        placed = true;
                        boxes.Dequeue();
                        continue;
                    }
                    var box = item.Text!;
                    int start = starts[i], end = start;
                    var y = top + (start == 0 ? box.Before : 0);
                    while (end < box.LineCount && y + box.LineTop[end] - box.LineTop[start] + box.LineHeight[end] <= bottom + 0.5f) end++;
                    if (end == start && end < box.LineCount)
                    {
                        if (placed) break;
                        end++;
                    }
                    if (end > start)
                    {
                        Place(box, start, end - start, x + left, y);
                        placed = true;
                        top = y + box.LineTop[end - 1] - box.LineTop[start] + box.LineHeight[end - 1];
                    }
                    if (end < box.LineCount)
                    {
                        starts[i] = end;
                        break;
                    }
                    starts[i] = 0;
                    boxes.Dequeue();
                    top += Math.Min(box.After, Math.Max(0, bottom - top));
                }
                height = Math.Max(height, top - cursor + gap / 2 + cell.Padding[2] * PX);
            }
            bool more = cells.Any(cell => cell.Boxes.Count > 0);
            height = more ? areaBottom - cursor : Math.Max(14 * PX, height);
            PlaceRow(table, shape, rowIndex, x, cursor, height);
            if (nestedTables != null)
                foreach (var item in nestedTables) PlaceBlocks([item.Table], item.X, item.Y, item.Width);
            cursor += height;
            if (!more) return true;
            float needed = 14 * PX;
            for (int i = 0; i < cells.Count; i++)
            {
                var (cell, _, boxes) = cells[i];
                if (!boxes.TryPeek(out var item) || starts[i] >= item.Text?.LineCount) continue;
                var first = item.Text is { } box ? (starts[i] == 0 ? box.Before : 0) + box.LineHeight[starts[i]] : item.Height;
                needed = Math.Max(needed, gap + (cell.Padding[0] + cell.Padding[2]) * PX + first);
            }
            advance(needed);
        }
    }

    void PlaceRow(Table table, TableShape shape, int rowIndex, float x, float y, float? fragmentHeight = null)
    {
        var row = table.Rows[rowIndex];
        var height = fragmentHeight ?? shape.RowHeights[rowIndex];
        var border = table.BorderColor ?? DefaultBorder;
        var column = 0;
        var gap = shape.Gaps[rowIndex];
        var gapInset = Math.Min(gap, Math.Max(0, height - 1)) / 2;
        height -= gapInset * 2;
        y += gapInset;
        var offset = gap / 2;
        const float line = 0.75f;
        foreach (var cell in row.Cells)
        {
            var width = CellWidth(shape, column, cell.Span) - gap;
            var cellX = x + table.CellOffset(shape.Width, offset, width);
            offset += width + gap;
            column += cell.Span;
            var cellHeight = cell.RowSpan > 1
                ? RequiredHeight(shape.RowHeights, rowIndex, cell.RowSpan, areaBottom - areaTop) - gapInset * 2
                : height;
            if (cell.Background is { } background) page.Decorations.Add(new Decoration { Rect = new Rect(cellX, y, width, height), Tone = background, Pattern = cell.Pattern });
            if (cell.Edges is { } edges)
            {
                foreach (var (side, edge) in edges)
                {
                    var thickness = edge.Width * PX;
                    var rect = side switch
                    {
                        'l' => new Rect(cellX, y, thickness, height),
                        'r' => new Rect(cellX + width - thickness, y, thickness, height),
                        'b' => new Rect(cellX, y + cellHeight - thickness, width, thickness),
                        _ => new Rect(cellX, y, width, thickness),
                    };
                    page.Decorations.Add(new Decoration { Rect = rect, Border = edge, Vertical = side is 'l' or 'r' });
                }
            }
            else if (table.Borders)
            {
                page.Decorations.Add(new Decoration { Rect = new Rect(cellX, y, line, height), Tone = border });
                if (cell.Merge != "c") page.Decorations.Add(new Decoration { Rect = new Rect(cellX, y, width, line), Tone = border });
            }
            if (fragmentHeight == null && shape.ContentHeights.TryGetValue(cell, out var measured))
            {
                var pad = cell.Padding;
                if (Rotated(cell))
                {
                    var extent = Math.Max(24, cellHeight - (pad[0] + pad[2]) * PX);
                    var breadth = width - (pad[1] + pad[3]) * PX;
                    var extra = Math.Max(0, breadth - MeasureBlocks(cell.Blocks, extent));
                    var inset = cell.Vertical switch { "center" => extra / 2, "bottom" => extra, _ => 0 };
                    var left = cellX + pad[3] * PX;
                    var top = y + pad[0] * PX;
                    var rotation = cell.Direction == "down"
                        ? new Matrix3x2(0, 1, -1, 0, left + breadth - inset, top)
                        : new Matrix3x2(0, -1, 1, 0, left + inset, top + extent);
                    var first = page.Placements.Count;
                    PlaceBlocks(cell.Blocks, 0, 0, extent);
                    for (var i = first; i < page.Placements.Count; i++)
                    {
                        page.Placements[i].Rotation = rotation;
                        page.Placements[i].CellBounds = new Rect(cellX, y, width, cellHeight);
                    }
                    continue;
                }
                var spare = Math.Max(0, cellHeight - measured - (pad[0] + pad[2]) * PX);
                var shift = cell.Vertical switch { "center" => spare / 2, "bottom" => spare, _ => 0 };
                var inner = Math.Max(24, width - (pad[1] + pad[3]) * PX);
                var origin = cellX + pad[3] * PX;
                var lineWidth = shape.LineWidths.GetValueOrDefault(cell, inner);
                var start = page.Placements.Count;
                PlaceBlocks(cell.Blocks, origin, y + pad[0] * PX + shift, lineWidth);
                if (lineWidth > inner || row.ExactHeight != null)
                {
                    var scale = cell.FitText ? inner / lineWidth : 1;
                    for (var i = start; i < page.Placements.Count; i++)
                    {
                        if (page.Placements[i].CellBounds != null) continue;
                        page.Placements[i].CellBounds = new Rect(origin, y, inner, cellHeight);
                        page.Placements[i].Rotation = Matrix3x2.CreateScale(scale, 1, new Vector2(origin, y));
                    }
                }
            }
        }
        if (table.Borders && row.Cells.All(cell => cell.Edges == null))
        {
            page.Decorations.Add(new Decoration { Rect = new Rect(x + shape.Width - gap / 2, y, line, height + line), Tone = border });
            var last = rowIndex == table.Rows.Count - 1;
            var nextStartsPage = !last && cursor + height + shape.RowHeights[rowIndex + 1] > areaBottom + 0.5f;
            if (last || nextStartsPage) page.Decorations.Add(new Decoration { Rect = new Rect(x, y + height, shape.Width, line), Tone = border });
        }
    }

    void PlaceBlocks(List<Block> blocks, float x, float y, float width)
    {
        foreach (var block in blocks)
        {
            switch (DisplayBlock(block))
            {
                case Paragraph paragraph:
                    var box = Ensure(paragraph, width);
                    box.Wrap([]);
                    var offset = 0;
                    foreach (var run in paragraph.Runs)
                    {
                        if (run.Picture is { Floats: true }) PlaceFloat(paragraph, offset, y + box.Before, false, x, width, false);
                        offset += run.Length;
                    }
                    Place(box, 0, box.LineCount, x, y + box.Before);
                    y += box.Height;
                    break;
                case Preserved preserved:
                    var shown = Ensure(preserved.Shown, width);
                    shown.Wrap([]);
                    Place(shown, 0, shown.LineCount, x, y + shown.Before);
                    y += shown.Height;
                    break;
                case Table table:
                    var shape = Measure(table, width);
                    var saved = cursor;
                    cursor = float.MinValue / 2;
                    for (var rowIndex = 0; rowIndex < table.Rows.Count; rowIndex++)
                    {
                        PlaceRow(table, shape, rowIndex, TableX(table, shape, x, width), y);
                        y += shape.RowHeights[rowIndex];
                    }
                    cursor = saved;
                    break;
            }
        }
    }
}
