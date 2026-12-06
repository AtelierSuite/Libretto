using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Graphics.Canvas;
using Windows.UI;

namespace Libretto.Pages;

public sealed partial class PageView
{
    /// Whether what is typed and deleted is recorded as changes.
    public bool Tracking { get; set; }
    /// Who is typing, for changes and comments.
    public string Author { get; set; } = "";

    // MARK: - Tracked changes

    bool IsOwnInsertion(Run run) =>
        run.Track == "ins" || (run.Track == null && run.Revision == "ins" && string.Equals(run.RevisionAuthor, Author, StringComparison.Ordinal));

    void MarkInserted(Run run)
    {
        run.Track = "ins";
        run.Revision = "ins";
        run.RevisionAuthor = Author;
    }

    bool IsOwnMark(Paragraph paragraph) => paragraph.MarkTrack == "ins"
        || (paragraph.MarkTrack == null && paragraph.MarkRevision == "ins" && string.Equals(paragraph.MarkAuthor, Author, StringComparison.Ordinal));

    /// Records a paragraph's mark as put in or taken out.
    void MarkParagraph(Paragraph paragraph, string kind)
    {
        paragraph.MarkRevision = kind;
        paragraph.MarkAuthor = Author;
        paragraph.MarkTrack = kind;
        paragraph.Touch();
    }

    /// Takes text out of a paragraph. While changes are tracked it is marked deleted instead, apart from what
    /// this author put in, which goes. Returns how much is gone.
    int Remove(Paragraph paragraph, int from, int to)
    {
        if (to <= from) return 0;
        if (!Tracking || IsCode)
        {
            paragraph.Delete(from, to);
            return to - from;
        }
        var first = paragraph.SplitAt(from);
        var last = paragraph.SplitAt(to);
        var gone = new List<(int From, int To)>();
        var offset = from;
        for (var index = first; index < last; index++)
        {
            var run = paragraph.Runs[index];
            var length = run.Length;
            if (length == 0) continue;
            if (IsOwnInsertion(run))
            {
                gone.Add((offset, offset + length));
            }
            else if (run.Revision != "del")
            {
                run.Track = "del";
                run.Revision = "del";
                run.RevisionAuthor = Author;
            }
            offset += length;
        }
        for (var index = gone.Count - 1; index >= 0; index--) paragraph.Delete(gone[index].From, gone[index].To);
        paragraph.Changed();
        return gone.Sum(range => range.To - range.From);
    }

    /// Each run of text marked as one change, in reading order.
    List<(Paragraph Paragraph, int From, int To)> Changes()
    {
        var result = new List<(Paragraph, int, int)>();
        foreach (var paragraph in flat)
        {
            var offset = 0;
            string? kind = null, author = null;
            var from = 0;
            foreach (var run in paragraph.Runs)
            {
                if (run.Revision != kind || (run.Revision != null && run.RevisionAuthor != author))
                {
                    if (kind != null) result.Add((paragraph, from, offset));
                    kind = run.Revision;
                    author = run.RevisionAuthor;
                    from = offset;
                }
                offset += run.Length;
            }
            if (kind != null) result.Add((paragraph, from, offset));
            if (paragraph.MarkRevision != null) result.Add((paragraph, paragraph.Length, paragraph.Length));
        }
        return result;
    }

    (Paragraph Paragraph, int From, int To)? ChangeAt(Position position)
    {
        if (doc == null || IsCode) return null;
        foreach (var change in Changes())
        {
            if (change.Paragraph == position.Paragraph && position.Offset >= change.From && position.Offset <= change.To) return change;
        }
        return null;
    }

    bool SelectionHasChange()
    {
        var (start, end) = Ordered();
        var first = flatIndex.GetValueOrDefault(start.Paragraph);
        var last = flatIndex.GetValueOrDefault(end.Paragraph);
        foreach (var change in Changes())
        {
            var index = flatIndex.GetValueOrDefault(change.Paragraph);
            if (index < first || index > last) continue;
            if (index == first && change.To <= start.Offset) continue;
            if (index == last && change.From >= end.Offset) continue;
            return true;
        }
        return false;
    }

    public int ChangeCount => doc == null || IsCode ? 0 : Changes().Count;

    /// Accepts or rejects the changes in the selection, or the change the caret is in.
    public Task ResolveChange(bool accept) => Command("revision", new JsonObject { ["accept"] = accept });

    /// Selects the next change after the selection, or the one before it.
    public void SelectChange(bool forward)
    {
        if (doc == null || IsCode) return;
        var changes = Changes();
        var (start, end) = Ordered();
        var startIndex = flatIndex.GetValueOrDefault(start.Paragraph);
        var endIndex = flatIndex.GetValueOrDefault(end.Paragraph);
        (Paragraph Paragraph, int From, int To)? found = null;
        if (IsCollapsed && ChangeAt(focus) is { } around)
        {
            found = around;
        }
        else if (forward)
        {
            foreach (var change in changes)
            {
                var index = flatIndex.GetValueOrDefault(change.Paragraph);
                if (index < endIndex || (index == endIndex && change.From < end.Offset)) continue;
                found = change;
                break;
            }
            found ??= changes.Count > 0 ? changes[0] : null;
        }
        else
        {
            for (var at = changes.Count - 1; at >= 0; at--)
            {
                var change = changes[at];
                var index = flatIndex.GetValueOrDefault(change.Paragraph);
                if (index > startIndex || (index == startIndex && change.To > start.Offset)) continue;
                found = change;
                break;
            }
            found ??= changes.Count > 0 ? changes[^1] : null;
        }
        if (found is not { } target) return;
        anchor = new Position(target.Paragraph, target.From);
        MoveTo(new Position(target.Paragraph, target.To), true);
    }

    // MARK: - Links

    public sealed record LinkInfo(string? Address, string Text);

    /// The link at the selection's start, and the whole of the text it covers.
    (Position Start, Position End, string Address)? LinkRange()
    {
        if (doc == null || IsCode) return null;
        var position = Ordered().Start;
        var paragraph = position.Paragraph;
        var offset = 0;
        for (var index = 0; index < paragraph.Runs.Count; index++)
        {
            var run = paragraph.Runs[index];
            var end = offset + run.Length;
            if (run.Link != null && run.Length > 0 && position.Offset >= offset && position.Offset <= end)
            {
                int first = index, last = index, from = offset, to = end;
                while (first > 0 && paragraph.Runs[first - 1].Link == run.Link)
                {
                    first--;
                    from -= paragraph.Runs[first].Length;
                }
                while (last < paragraph.Runs.Count - 1 && paragraph.Runs[last + 1].Link == run.Link)
                {
                    last++;
                    to += paragraph.Runs[last].Length;
                }
                return (new Position(paragraph, from), new Position(paragraph, to), run.Link);
            }
            offset = end;
        }
        return null;
    }

    static string Shown(Paragraph paragraph, int from, int to) =>
        paragraph.Text[Math.Min(from, paragraph.Length)..Math.Min(to, paragraph.Length)].Replace("\uFFFC", "").Replace("\u200B", "").Replace('\u2028', ' ');

    /// What the link dialog starts with: the link being edited, if any, and the text it would cover.
    public LinkInfo LinkContext()
    {
        if (LinkRange() is { } link) return new LinkInfo(link.Address, Shown(link.Start.Paragraph, link.Start.Offset, link.End.Offset));
        if (doc == null) return new LinkInfo(null, "");
        var (start, end) = Ordered();
        return new LinkInfo(null, Shown(start.Paragraph, start.Offset, start.Paragraph == end.Paragraph ? end.Offset : start.Paragraph.Length));
    }

    /// Links the selection, or the link it is in, to `address`, showing `text`.
    public async Task SetLink(string address, string text)
    {
        if (doc == null || IsCode || busy) return;
        var before = LinkContext();
        if (LinkRange() is { } link)
        {
            anchor = link.Start;
            focus = link.End;
        }
        var (start, end) = Ordered();
        var arguments = new JsonObject { ["address"] = address };
        var shown = text.Length > 0 ? text : address.Trim();
        var replaces = start == end || (start.Paragraph == end.Paragraph && shown != before.Text);
        if (replaces) arguments["text"] = shown;
        var id = start.Paragraph.Id;
        var caret = start.Offset + (replaces ? shown.Length : end.Offset - start.Offset);
        await Command("link", arguments);
        if (start.Paragraph != end.Paragraph) return;
        var paragraph = flat.FirstOrDefault(candidate => candidate.Id == id);
        if (paragraph != null) MoveTo(new Position(paragraph, Math.Min(caret, paragraph.Length)), false);
    }

    public async Task RemoveLink()
    {
        if (LinkRange() is not { } link) return;
        anchor = link.Start;
        focus = link.End;
        await Command("unlink", new JsonObject());
    }

    public string? LinkAddress => LinkRange()?.Address;

    // MARK: - Comments

    public sealed record CommentMark(string Id, string StartParagraph, int Start, string EndParagraph, int End, bool Done);

    List<CommentMark> commentMarks = new();
    List<(string Id, Position Start, Position End, bool Done)> commentRanges = new();

    /// Where the document's comments are, as the engine last said.
    public void SetComments(IEnumerable<CommentMark> marks)
    {
        commentMarks = marks.ToList();
        PlaceComments();
        canvas.Invalidate();
    }

    void PlaceComments()
    {
        commentRanges.Clear();
        if (doc == null || IsCode || commentMarks.Count == 0) return;
        var byId = new Dictionary<string, Paragraph>(StringComparer.OrdinalIgnoreCase);
        foreach (var paragraph in flat) byId.TryAdd(paragraph.Id, paragraph);
        foreach (var mark in commentMarks)
        {
            if (!byId.TryGetValue(mark.StartParagraph, out var first) || !byId.TryGetValue(mark.EndParagraph, out var last)) continue;
            commentRanges.Add((mark.Id, new Position(first, Math.Min(mark.Start, first.Length)), new Position(last, Math.Min(mark.End, last.Length)), mark.Done));
        }
    }

    bool Touches((string Id, Position Start, Position End, bool Done) comment)
    {
        var (start, end) = Ordered();
        int a = flatIndex.GetValueOrDefault(comment.Start.Paragraph), b = flatIndex.GetValueOrDefault(comment.End.Paragraph);
        int s = flatIndex.GetValueOrDefault(start.Paragraph), e = flatIndex.GetValueOrDefault(end.Paragraph);
        var startsAfter = a > e || (a == e && (IsCollapsed ? comment.Start.Offset > end.Offset : comment.Start.Offset >= end.Offset));
        var endsBefore = b < s || (b == s && (IsCollapsed ? comment.End.Offset < start.Offset : comment.End.Offset <= start.Offset));
        return !startsAfter && !endsBefore;
    }

    /// The comments on the text at the selection.
    public List<string> SelectedComments() => commentRanges.Where(Touches).Select(comment => comment.Id).ToList();

    /// Selects the text a comment is on and brings it into view.
    public void SelectComment(string id)
    {
        foreach (var comment in commentRanges)
        {
            if (comment.Id != id) continue;
            anchor = comment.Start;
            MoveTo(comment.End, true);
            return;
        }
    }

    /// Comments on the selection, or on the word at the caret.
    public async Task AddComment(string text)
    {
        if (doc == null || IsCode || busy || text.Length == 0) return;
        if (IsCollapsed)
        {
            var (from, to) = WordAround(focus);
            if (to <= from || focus.Paragraph.Text[from..to].Trim().Length == 0) return;
            anchor = new Position(focus.Paragraph, from);
            focus = new Position(focus.Paragraph, to);
        }
        var end = Ordered().End;
        await Command("comment", new JsonObject { ["op"] = "add", ["text"] = text, ["author"] = Author });
        var paragraph = flat.FirstOrDefault(candidate => candidate.Id == end.Paragraph.Id);
        if (paragraph != null) MoveTo(new Position(paragraph, Math.Min(end.Offset, paragraph.Length)), false);
    }

    public bool CanComment
    {
        get
        {
            if (doc == null || IsCode) return false;
            if (!IsCollapsed) return true;
            var (from, to) = WordAround(focus);
            return to > from && focus.Paragraph.Text[from..to].Trim().Length > 0;
        }
    }

    public Task CommentOperation(string operation, string id, string? text = null, bool? done = null)
    {
        var arguments = new JsonObject { ["op"] = operation, ["id"] = id, ["author"] = Author };
        if (text != null) arguments["text"] = text;
        if (done is { } isDone) arguments["done"] = isDone;
        return Command("comment", arguments, selection: false);
    }

    void DrawComments(CanvasDrawingSession session, Placement placement)
    {
        var box = placement.Box;
        if (!flatIndex.TryGetValue(box.Paragraph, out var index)) return;
        foreach (var comment in commentRanges)
        {
            var first = flatIndex.GetValueOrDefault(comment.Start.Paragraph);
            var last = flatIndex.GetValueOrDefault(comment.End.Paragraph);
            if (index < first || index > last) continue;
            var from = index == first ? comment.Start.Offset : 0;
            var to = index == last ? comment.End.Offset : box.Paragraph.Length;
            var strength = Touches(comment) ? 2 : 1;
            var alpha = (byte)((comment.Done ? 24 : 46) * strength);
            var color = dark ? Color.FromArgb(alpha, 0xFF, 0xC1, 0x07) : Color.FromArgb(alpha, 0xFF, 0xB3, 0x00);
            foreach (var bounds in box.Regions(from, to))
            {
                var y = placement.Top - box.LineTop[placement.FirstLine] + (float)bounds.Y;
                if (y < placement.Top - 1 || y > placement.Bottom) continue;
                session.FillRectangle(placement.X + box.TextX + (float)bounds.X, y, (float)bounds.Width, (float)bounds.Height, color);
            }
        }
    }
}
