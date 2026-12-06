using System.Numerics;
using Microsoft.Graphics.Canvas;
using Windows.Foundation;
using Windows.UI;

namespace Libretto.Pages;

public sealed partial class PageView
{
    const float CodeMargin = 60;

    readonly TextPainter paperPainter = new() { TextColor = Color.FromArgb(255, 0, 0, 0), RevisionColor = Color.FromArgb(255, 0xC6, 0x28, 0x28) };
    PageLayout? paperLayout;
    readonly List<(int First, int Count, float Top)> paperSlices = new();
    Size paperSize;
    List<(int Start, int Length, Color Color)>?[]? screenTints;

    /// The size of the document's first page in DIPs, and whether it is wider than it is tall.
    public Size FirstPageSize => layout is { Pages.Count: > 0 } && !IsCode ? new Size(layout.Pages[0].Width, layout.Pages[0].Height) : new Size(816, 1056);

    /// Readies the document for paper of a size, in DIPs, and returns how many sheets it takes.
    public int BeginPrint(Size paper)
    {
        if (doc == null || layout == null) return 0;
        paperPainter.PictureSource = PictureFor;
        paperSize = paper;
        if (!IsCode) return layout.Pages.Count;
        // Text and source code have no pages of their own: the lines wrap to the paper and fill it a sheet at a time.
        paperLayout = new PageLayout(doc, CanvasDevice.GetSharedDevice(), (float)Math.Max(240, paper.Width - CodeMargin * 2 + 16));
        paperSlices.Clear();
        var placements = paperLayout.Pages[0].Placements;
        var room = (float)paper.Height - CodeMargin * 2;
        var first = 0;
        for (var index = 0; index < placements.Count; index++)
        {
            if (index > first && placements[index].Bottom - placements[first].Top > room)
            {
                paperSlices.Add((first, index - first, placements[first].Top));
                first = index;
            }
        }
        if (placements.Count > first) paperSlices.Add((first, placements.Count - first, placements[first].Top));
        return Math.Max(1, paperSlices.Count);
    }

    /// Draws one sheet, counted from 0, as it is on paper: no selection, and in the colours of light appearance.
    public void DrawPrintPage(CanvasDrawingSession session, int index, Size? paper = null)
    {
        if (doc == null || layout == null) return;
        if (paper is { } size) paperSize = size;
        var before = session.Transform;
        if (!IsCode)
        {
            if (index < 0 || index >= layout.Pages.Count) return;
            var page = layout.Pages[index];
            var scale = (float)Math.Min(1, Math.Min(paperSize.Width / page.Width, paperSize.Height / page.Height));
            var x = ((float)paperSize.Width - page.Width * scale) / 2;
            var y = ((float)paperSize.Height - page.Height * scale) / 2;
            session.Transform = Matrix3x2.CreateTranslation(-page.X, -page.Top) * Matrix3x2.CreateScale(scale) * Matrix3x2.CreateTranslation(x, y) * before;
            DrawPage(session, page, index, paperPainter, false, float.MinValue, float.MaxValue, onScreen: false);
        }
        else if (paperLayout != null && index >= 0 && index < paperSlices.Count)
        {
            var slice = paperSlices[index];
            var placements = paperLayout.Pages[0].Placements;
            session.Transform = Matrix3x2.CreateTranslation(CodeMargin - 40, CodeMargin - slice.Top) * before;
            for (var at = slice.First; at < slice.First + slice.Count; at++)
            {
                var placement = placements[at];
                placement.Box.Draw(session, paperPainter, placement.X, placement.Top, placement.FirstLine, placement.LineCount, null);
                if (placement.FirstLine == 0 && flatIndex.TryGetValue(placement.Box.Paragraph, out var line)) DrawLineNumber(session, placement, line + 1, false);
            }
        }
        session.Transform = before;
    }

    /// The size of a sheet, counted from 0, when each page is printed on paper of its own size.
    public Size SheetSize(int index) =>
        !IsCode && layout != null && index >= 0 && index < layout.Pages.Count ? new Size(layout.Pages[index].Width, layout.Pages[index].Height) : paperSize;

    /// Source code is printed in the colours it has in light appearance.
    public async Task PreparePaperColours()
    {
        await LoadPictures();
        if (doc == null || !IsCode || !dark) return;
        screenTints = flat.Select(paragraph => paragraph.Tints).ToArray();
        dark = false;
        await Highlight();
        dark = true;
    }

    /// Puts the document back as it is on screen.
    public void EndPrint()
    {
        if (paperLayout == null && screenTints == null) return;
        paperLayout = null;
        paperSlices.Clear();
        if (screenTints != null && doc != null && screenTints.Length == flat.Count)
        {
            for (var index = 0; index < flat.Count; index++) flat[index].Tints = screenTints[index];
        }
        screenTints = null;
        Relayout();
    }
}
