using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;
using Windows.UI;

namespace Libretto.Pages;

public sealed partial class PageView
{
    // What the input method has typed and not settled: it is in the text, and still the text box's to change.
    Position pendingStart;
    int pendingLength;
    bool composing, settling;
    // Formatting turned on with nothing selected, for what is typed next.
    JsonObject? pendingPatch;
    bool newStep;

    // MARK: - Typing

    void BindInput()
    {
        input.GotFocus += (_, _) => { focused = true; caretOn = true; blink.Start(); canvas.Invalidate(); };
        input.LostFocus += (_, _) => { focused = false; blink.Stop(); SettleComposition(); canvas.Invalidate(); };
        input.TextCompositionStarted += (_, _) => composing = true;
        input.TextCompositionEnded += (_, _) =>
        {
            composing = false;
            DispatcherQueue.TryEnqueue(() => { if (!composing) Settle(); });
        };
        input.TextChanged += (_, _) =>
        {
            if (settling || doc == null || busy) return;
            Mirror(input.Text);
            if (!composing) Settle();
        };
        input.Paste += (_, e) =>
        {
            e.Handled = true;
            _ = Paste();
        };
        input.PreviewKeyDown += OnKeyDown;
    }

    /// Makes the text show what the text box holds, in place of what it held before.
    void Mirror(string text)
    {
        if (pendingLength == 0)
        {
            if (text.Length == 0) return;
            if (!IsCollapsed) DeleteSelection();
            pendingStart = focus;
        }
        var paragraph = pendingStart.Paragraph;
        if (pendingLength > 0) paragraph.Delete(pendingStart.Offset, pendingStart.Offset + pendingLength);
        if (text.Length > 0) paragraph.Insert(pendingStart.Offset, text, TypingRun(paragraph, pendingStart.Offset), composing);
        pendingLength = text.Length;
        anchor = focus = new Position(paragraph, pendingStart.Offset + pendingLength);
        AfterEdit(sync: !composing);
    }

    /// What was typed is the document's from here on.
    void Settle()
    {
        if (pendingLength > 0)
        {
            var paragraph = pendingStart.Paragraph;
            foreach (var run in paragraph.Runs.Where(run => run.Composing)) run.Composing = false;
            paragraph.Changed();
            pendingLength = 0;
            pendingPatch = null;
            AfterEdit();
        }
        if (input.Text.Length > 0)
        {
            settling = true;
            input.Text = "";
            settling = false;
        }
    }

    void SettleComposition()
    {
        composing = false;
        Settle();
    }

    /// The look of text typed at a place when formatting was turned on with nothing selected.
    Run? TypingRun(Paragraph paragraph, int offset)
    {
        if (doc == null || doc.IsCode) return null;
        var here = paragraph.RunAt(offset);
        var tracked = Tracking && !(here is { Kind: RunKind.Text } && IsOwnInsertion(here));
        if (pendingPatch == null && !tracked) return null;
        var template = here?.Clone() ?? new Run { Style = doc.DefaultRun };
        if (tracked) MarkInserted(template);
        if (pendingPatch == null) return template;
        var look = doc.Looks[Math.Clamp(template.Style, 0, doc.Looks.Count - 1)].Clone();
        template.Patch ??= new JsonObject();
        foreach (var (key, value) in pendingPatch)
        {
            template.Patch[key] = value?.DeepClone();
            var on = value?.GetValueKind() == JsonValueKind.True;
            switch (key)
            {
                case "b": look.Bold = on; break;
                case "i": look.Italic = on; break;
                case "u": look.Underline = on ? "single" : null; break;
                case "x": look.Strike = on ? 1 : 0; break;
            }
        }
        template.Style = doc.LookIndex(look);
        return template;
    }

    void AfterEdit(bool sync = true)
    {
        goalX = null;
        caretOn = true;
        Relayout();
        FindAgain();
        Reveal();
        if (sync)
        {
            syncTimer.Stop();
            syncTimer.Start();
        }
        SelectionChanged?.Invoke();
    }

    void MoveTo(Position position, bool extend, bool keepGoal = false)
    {
        SettleComposition();
        focus = position;
        if (!extend) anchor = position;
        if (!keepGoal) goalX = null;
        pendingPatch = null;
        newStep = true;
        caretOn = true;
        Reveal();
        PlaceInput();
        canvas.Invalidate();
        SelectionChanged?.Invoke();
    }

    void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (composing || doc == null) return;
        var control = IsDown(VirtualKey.Control);
        var shift = IsDown(VirtualKey.Shift);
        var alt = IsDown(VirtualKey.Menu);
        e.Handled = true;
        if (busy) return;
        switch (e.Key)
        {
            case VirtualKey.Left: Step(-1, shift, control); return;
            case VirtualKey.Right: Step(1, shift, control); return;
            case VirtualKey.Up: Vertical(-1, shift); return;
            case VirtualKey.Down: Vertical(1, shift); return;
            case VirtualKey.PageUp: Vertical(-Math.Max(1, (int)(canvas.ActualHeight / zoom / 22)), shift); return;
            case VirtualKey.PageDown: Vertical(Math.Max(1, (int)(canvas.ActualHeight / zoom / 22)), shift); return;
            case VirtualKey.Home:
                MoveTo(control ? new Position(flat[0], 0) : LineEdge(false), shift);
                return;
            case VirtualKey.End:
                MoveTo(control ? new Position(flat[^1], flat[^1].Length) : LineEdge(true), shift);
                return;
            case VirtualKey.Back: DeleteBackward(control); return;
            case VirtualKey.Delete: DeleteForward(control); return;
            case VirtualKey.Enter:
                if (control && !IsCode) InsertBreak(RunKind.Page);
                else if (shift && !IsCode) InsertBreak(RunKind.Break);
                else SplitParagraph();
                return;
            case VirtualKey.Tab:
                if (!control && !alt)
                {
                    if (!IsCode && focus.Paragraph.Cell != null) NextCell(shift);
                    else if (IsCode) InsertText("\t");
                    else InsertBreak(RunKind.Tab);
                    return;
                }
                break;
        }
        if (control && !alt)
        {
            switch (e.Key)
            {
                case VirtualKey.A: SelectAll(); return;
                case VirtualKey.C: Copy(); return;
                case VirtualKey.X: Cut(); return;
                case VirtualKey.V: _ = Paste(shift); return;
                case VirtualKey.Z: _ = shift ? Redo() : Undo(); return;
                case VirtualKey.Y: _ = Redo(); return;
            }
        }
        if ((control || alt || (e.Key >= VirtualKey.F1 && e.Key <= VirtualKey.F12)) && ShortcutPressed?.Invoke(e.Key, shift, alt) == true) return;
        e.Handled = false;
    }

    // MARK: - Moving

    static int Class(char character)
    {
        if (char.IsWhiteSpace(character)) return 0;
        if (character >= 0x2E80) return 3 + character;
        return char.IsLetterOrDigit(character) || character == '_' || character == '\'' ? 1 : 2;
    }

    (int From, int To) WordAround(Position position)
    {
        var text = position.Paragraph.Text;
        if (text.Length == 0) return (0, 0);
        var at = Math.Clamp(position.Offset, 0, text.Length - 1);
        var kind = Class(text[at]);
        int from = at, to = at + 1;
        if (kind < 3)
        {
            while (from > 0 && Class(text[from - 1]) == kind) from--;
            while (to < text.Length && Class(text[to]) == kind) to++;
        }
        return (from, to);
    }

    Position Neighbour(Position position, int direction, bool byWord)
    {
        var paragraph = position.Paragraph;
        var index = flatIndex.GetValueOrDefault(paragraph);
        if (direction < 0)
        {
            if (position.Offset == 0) return index > 0 ? new Position(flat[index - 1], flat[index - 1].Length) : position;
            var text = paragraph.Text;
            var offset = position.Offset - 1;
            if (byWord)
            {
                while (offset > 0 && Class(text[offset]) == 0) offset--;
                var kind = Class(text[offset]);
                while (offset > 0 && kind < 3 && Class(text[offset - 1]) == kind) offset--;
            }
            else if (offset > 0 && char.IsLowSurrogate(text[offset]))
            {
                offset--;
            }
            return new Position(paragraph, offset);
        }
        else
        {
            if (position.Offset >= paragraph.Length) return index < flat.Count - 1 ? new Position(flat[index + 1], 0) : position;
            var text = paragraph.Text;
            var offset = position.Offset + 1;
            if (byWord)
            {
                var kind = Class(text[offset - 1]);
                while (offset < text.Length && kind is > 0 and < 3 && Class(text[offset]) == kind) offset++;
                while (offset < text.Length && Class(text[offset]) == 0) offset++;
            }
            else if (offset < text.Length && char.IsLowSurrogate(text[offset]))
            {
                offset++;
            }
            return new Position(paragraph, offset);
        }
    }

    void Step(int direction, bool extend, bool byWord)
    {
        if (!extend && !IsCollapsed)
        {
            var (start, end) = Ordered();
            MoveTo(direction < 0 ? start : end, false);
            return;
        }
        MoveTo(Neighbour(focus, direction, byWord), extend);
    }

    void Vertical(int lines, bool extend)
    {
        if (CaretRect(focus) is not { } caret || layout == null) return;
        goalX ??= PlacementOf(focus) is { CellBounds: not null } rotated
            ? rotated.Local(new((float)caret.X, (float)caret.Y)).X
            : (float)caret.X;
        var position = focus;
        var direction = Math.Sign(lines);
        for (var step = 0; step < Math.Abs(lines); step++)
        {
            var box = position.Paragraph.Box;
            if (box == null) break;
            var current = box.LineOf(position.Offset);
            var line = current + direction;
            // Past the lines beside this one, across a picture.
            while (line >= 0 && line < box.LineCount && box.LineTop[line] == box.LineTop[current]) line += direction;
            var paragraph = position.Paragraph;
            if (line < 0 || line >= box.LineCount)
            {
                var index = flatIndex.GetValueOrDefault(paragraph) + direction;
                if (index < 0 || index >= flat.Count)
                {
                    position = new Position(paragraph, direction < 0 ? 0 : paragraph.Length);
                    break;
                }
                paragraph = flat[index];
                box = paragraph.Box;
                if (box == null) break;
                line = direction < 0 ? box.LineCount - 1 : 0;
            }
            if (!layout.Placed.TryGetValue(paragraph, out var list) || list.Count == 0) break;
            var placement = list.FirstOrDefault(candidate => line >= candidate.FirstLine && line < candidate.FirstLine + candidate.LineCount) ?? list[0];
            position = new Position(paragraph, box.Hit(goalX.Value - placement.X - box.TextX, box.LineTop[line] + box.LineHeight[line] / 2));
        }
        MoveTo(position, extend, keepGoal: true);
    }

    Position LineEdge(bool end)
    {
        var box = focus.Paragraph.Box;
        if (box == null) return focus;
        var line = box.LineOf(focus.Offset);
        if (!end) return new Position(focus.Paragraph, Math.Max(0, box.LineStart[line] - box.Prefix));
        if (line == box.LineCount - 1) return new Position(focus.Paragraph, focus.Paragraph.Length);
        var next = box.LineStart[line + 1] - box.Prefix;
        var text = focus.Paragraph.Text;
        // Before the space or break the line wrapped at.
        if (next > 0 && next <= text.Length && (text[next - 1] == ' ' || text[next - 1] == '\u2028')) next--;
        return new Position(focus.Paragraph, next);
    }

    public void SelectAll()
    {
        if (doc == null) return;
        SettleComposition();
        anchor = new Position(flat[0], 0);
        focus = new Position(flat[^1], flat[^1].Length);
        canvas.Invalidate();
        SelectionChanged?.Invoke();
    }

    // MARK: - Editing

    void RemoveBlock(Block block)
    {
        block.Container?.Remove(block);
        structureChanged = true;
        for (var cell = block.Cell; cell != null; cell = cell.Table.Cell) cell.Table.Dirty = true;
    }

    /// Takes the selected text out. Returns whether paragraphs went with it.
    bool DeleteSelection()
    {
        if (IsCollapsed) return false;
        var (start, end) = Ordered();
        var structural = false;
        if (start.Paragraph == end.Paragraph)
        {
            var gone = Remove(start.Paragraph, start.Offset, end.Offset);
            if (Tracking) start = new Position(start.Paragraph, end.Offset - gone);
        }
        else if (Tracking && !IsCode)
        {
            // Marked as deleted where it stands: the paragraphs stay apart until the change is accepted.
            var first = flatIndex[start.Paragraph];
            var last = flatIndex[end.Paragraph];
            var gone = 0;
            for (var index = first; index <= last; index++)
            {
                var paragraph = flat[index];
                gone = Remove(paragraph, index == first ? start.Offset : 0, index == last ? end.Offset : paragraph.Length);
                if (index < last && paragraph.Container == flat[index + 1].Container && paragraph.MarkRevision != "del" && !IsOwnMark(paragraph)) MarkParagraph(paragraph, "del");
            }
            start = new Position(end.Paragraph, end.Offset - gone);
        }
        else
        {
            var first = flatIndex[start.Paragraph];
            var last = flatIndex[end.Paragraph];
            structural = true;
            if (start.Paragraph.Container == end.Paragraph.Container)
            {
                // What is left of the last paragraph joins the first, and everything between goes.
                var container = start.Paragraph.Container!;
                start.Paragraph.Delete(start.Offset, start.Paragraph.Length);
                end.Paragraph.Delete(0, end.Offset);
                Join(start.Paragraph, end.Paragraph);
                var from = container.IndexOf(start.Paragraph) + 1;
                var to = container.IndexOf(end.Paragraph);
                for (var index = to; index >= from; index--) RemoveBlock(container[index]);
            }
            else
            {
                // Across table cells: the text goes and the cells stay.
                for (var index = first; index <= last; index++)
                {
                    var paragraph = flat[index];
                    paragraph.Delete(index == first ? start.Offset : 0, index == last ? end.Offset : paragraph.Length);
                }
            }
            Index();
        }
        anchor = focus = start;
        return structural;
    }

    /// Appends `second`'s text to `first`. `second` is left for the caller to remove.
    static void Join(Paragraph first, Paragraph second)
    {
        if (first.Markers != null && second.Runs.Count > 0)
        {
            second.Runs[0].Markers = [.. first.Markers, .. second.Runs[0].Markers ?? []];
            first.Markers = null;
        }
        first.Runs.AddRange(second.Runs);
        if (second.Markers != null) first.Markers = [.. first.Markers ?? [], .. second.Markers];
        // The mark that is left is the second's.
        if (first.MarkRevision != null || second.MarkRevision != null) first.MarkTrack = second.MarkTrack ?? second.MarkRevision ?? "";
        first.MarkRevision = second.MarkRevision;
        first.MarkAuthor = second.MarkAuthor;
        first.Changed();
    }

    public void InsertText(string text)
    {
        if (doc == null || text.Length == 0) return;
        SettleComposition();
        DeleteSelection();
        var lines = text.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        var paragraph = focus.Paragraph;
        var offset = focus.Offset;
        for (var index = 0; index < lines.Length; index++)
        {
            if (index > 0)
            {
                paragraph = Split(paragraph, offset);
                offset = 0;
            }
            var line = lines[index];
            if (line.Length > 0)
            {
                paragraph.Insert(offset, line, TypingRun(paragraph, offset));
                offset += line.Length;
            }
        }
        if (lines.Length > 1) Index();
        pendingPatch = null;
        anchor = focus = new Position(paragraph, offset);
        AfterEdit();
    }

    /// Divides a paragraph at `offset` and returns the second half, which keeps the paragraph's own identity.
    Paragraph Split(Paragraph paragraph, int offset)
    {
        var at = paragraph.SplitAt(offset);
        var head = new Paragraph
        {
            Id = Guid.NewGuid().ToString().ToUpperInvariant(), Origin = paragraph.Origin ?? paragraph.Id, Container = paragraph.Container,
            Cell = paragraph.Cell, Look = paragraph.Look, Label = paragraph.Label, LabelStyle = paragraph.LabelStyle, Bullet = paragraph.Bullet, StyleId = paragraph.StyleId,
            Heading = paragraph.Heading, PageBreakBefore = paragraph.PageBreakBefore, KeepNext = paragraph.KeepNext,
            KeepLines = paragraph.KeepLines, WidowControl = paragraph.WidowControl,
        };
        if (Tracking && !doc!.IsCode) MarkParagraph(head, "ins");
        head.Runs.AddRange(paragraph.Runs.Take(at));
        paragraph.Runs.RemoveRange(0, at);
        if (paragraph.Runs.Count == 0 && head.Runs.Count > 0) paragraph.Runs.Add(Paragraph.Hollow(head.Runs[^1]));
        if (head.Runs.Count == 0 && paragraph.Runs.Count > 0) head.Runs.Add(Paragraph.Hollow(paragraph.Runs[0]));
        paragraph.PageBreakBefore = false;
        if (doc!.IsCode) head.Origin = null;
        var container = paragraph.Container!;
        container.Insert(container.IndexOf(paragraph), head);
        structureChanged = true;
        head.Changed();
        paragraph.Changed();
        return paragraph;
    }

    void SplitParagraph()
    {
        SettleComposition();
        DeleteSelection();
        var paragraph = focus.Paragraph;
        var indent = "";
        if (IsCode)
        {
            var text = paragraph.Text;
            var count = 0;
            while (count < text.Length && count < focus.Offset && (text[count] == ' ' || text[count] == '\t')) count++;
            indent = text[..count];
        }
        var tail = Split(paragraph, focus.Offset);
        if (indent.Length > 0) tail.Insert(0, indent);
        Index();
        newStep = true;
        anchor = focus = new Position(tail, indent.Length);
        AfterEdit();
    }

    void InsertBreak(RunKind kind)
    {
        SettleComposition();
        DeleteSelection();
        var paragraph = focus.Paragraph;
        var template = paragraph.RunAt(focus.Offset);
        var run = new Run { Kind = kind, Reference = template?.Reference, Style = template?.Style ?? doc!.DefaultRun };
        if (Tracking) MarkInserted(run);
        paragraph.InsertRun(focus.Offset, run);
        anchor = focus = new Position(paragraph, focus.Offset + 1);
        AfterEdit();
    }

    public void InsertPageBreak()
    {
        if (doc == null || IsCode || busy) return;
        InsertBreak(RunKind.Page);
    }

    void DeleteBackward(bool byWord)
    {
        SettleComposition();
        if (!IsCollapsed)
        {
            DeleteSelection();
            AfterEdit();
            return;
        }
        if (focus.Offset > 0)
        {
            var previous = Neighbour(focus, -1, byWord);
            Remove(focus.Paragraph, previous.Offset, focus.Offset);
            anchor = focus = previous;
            AfterEdit();
            return;
        }
        var paragraph = focus.Paragraph;
        var container = paragraph.Container!;
        var index = container.IndexOf(paragraph);
        if (index <= 0 || container[index - 1] is not Paragraph before) return;
        if (Tracking && !IsCode && !IsOwnMark(before))
        {
            // The paragraphs stay apart, the mark between them a deletion, until the change is accepted.
            if (before.MarkRevision != "del") MarkParagraph(before, "del");
            anchor = focus = new Position(before, before.Length);
            AfterEdit();
            return;
        }
        var offset = before.Length;
        Join(before, paragraph);
        RemoveBlock(paragraph);
        Index();
        newStep = true;
        anchor = focus = new Position(before, offset);
        AfterEdit();
    }

    void DeleteForward(bool byWord)
    {
        SettleComposition();
        if (!IsCollapsed)
        {
            DeleteSelection();
            AfterEdit();
            return;
        }
        var paragraph = focus.Paragraph;
        if (focus.Offset < paragraph.Length)
        {
            var next = Neighbour(focus, 1, byWord);
            var gone = Remove(paragraph, focus.Offset, next.Offset);
            if (Tracking) anchor = focus = new Position(paragraph, next.Offset - gone);
            AfterEdit();
            return;
        }
        var container = paragraph.Container!;
        var index = container.IndexOf(paragraph);
        if (index >= container.Count - 1 || container[index + 1] is not Paragraph after) return;
        if (Tracking && !IsCode && !IsOwnMark(paragraph))
        {
            if (paragraph.MarkRevision != "del") MarkParagraph(paragraph, "del");
            anchor = focus = new Position(after, 0);
            AfterEdit();
            return;
        }
        Join(paragraph, after);
        RemoveBlock(after);
        Index();
        newStep = true;
        AfterEdit();
    }

    void NextCell(bool backward)
    {
        var cell = focus.Paragraph.Cell;
        if (cell == null) return;
        var cells = cell.Table.Rows.SelectMany(row => row.Cells).Where(candidate => candidate.Merge != "c").ToList();
        var index = cells.IndexOf(cell) + (backward ? -1 : 1);
        if (index < 0 || index >= cells.Count) return;
        var target = cells[index].Blocks.OfType<Paragraph>().FirstOrDefault();
        if (target == null) return;
        anchor = new Position(target, 0);
        MoveTo(new Position(target, target.Length), true);
    }

    public void DeleteSelected()
    {
        if (IsCollapsed || busy) return;
        SettleComposition();
        DeleteSelection();
        AfterEdit();
    }

    // MARK: - Talking to the engine

    /// Sends what was typed to the engine, if anything.
    public async Task Flush()
    {
        syncTimer.Stop();
        if (doc == null || composing) return;
        if (doc.IsCode)
        {
            if (!doc.Blocks.Any(block => block.Dirty) && !codeChanged) return;
            codeChanged = false;
            foreach (var block in doc.Blocks) block.Dirty = false;
            var text = string.Join("\n", flat.Select(paragraph => paragraph.Text));
            await engine.Call("setText", new JsonObject { ["text"] = text });
            Edited?.Invoke();
            await Highlight();
            return;
        }
        if (!AnyDirty(doc.Blocks) && !structureChanged) return;
        structureChanged = false;
        var blocks = doc.EditBlocks();
        var step = newStep;
        newStep = false;
        var result = await engine.Call("edit", new JsonObject { ["blocks"] = blocks, ["step"] = step, ["author"] = Author });
        if (!result.Ok)
        {
            Failed?.Invoke(result.Error ?? "");
            await Refresh();
            return;
        }
        if (result.Result.ValueKind == JsonValueKind.Object && result.Result.TryGetProperty("labels", out var labels)) Relabel(labels);
        Edited?.Invoke();
    }

    bool structureChanged, codeChanged;

    static bool AnyDirty(List<Block> blocks) => blocks.Any(block => block.Dirty);

    void Relabel(JsonElement labels)
    {
        var changed = false;
        Dictionary<string, Paragraph>? byId = null;
        foreach (var entry in labels.EnumerateObject())
        {
            byId ??= flat.GroupBy(paragraph => paragraph.Id, StringComparer.OrdinalIgnoreCase).ToDictionary(group => group.Key, group => group.First(), StringComparer.OrdinalIgnoreCase);
            if (!byId.TryGetValue(entry.Name, out var paragraph)) continue;
            var label = entry.Value.GetString();
            if (paragraph.Label != label) paragraph.Bullet = null;
            paragraph.Label = string.IsNullOrEmpty(label) ? null : label;
            paragraph.Box = null;
            changed = true;
        }
        if (changed) Relayout();
    }

    /// Runs an engine command on the selection, then draws the document again.
    async Task Command(string command, JsonObject arguments, bool selection = true)
    {
        if (doc == null || busy || IsCode) return;
        SettleComposition();
        busy = true;
        try
        {
            await Flush();
            if (selection)
            {
                var (start, end) = Ordered();
                arguments["a"] = new JsonObject { ["p"] = start.Paragraph.Id, ["o"] = start.Offset };
                arguments["f"] = new JsonObject { ["p"] = end.Paragraph.Id, ["o"] = end.Offset };
            }
            var result = await engine.Call(command, arguments);
            if (!result.Ok) Failed?.Invoke(result.Error ?? "");
            await Refresh();
            Edited?.Invoke();
        }
        finally
        {
            busy = false;
        }
    }

    public Task Format(JsonObject set)
    {
        if (IsCollapsed && doc != null && !IsCode && set.All(entry => entry.Key is "b" or "i" or "u" or "x"))
        {
            pendingPatch ??= new JsonObject();
            foreach (var (key, value) in set) pendingPatch[key] = value?.DeepClone();
            SelectionChanged?.Invoke();
            return Task.CompletedTask;
        }
        return Command("format", new JsonObject { ["set"] = set });
    }

    public Task SetParagraph(JsonObject set) => Command("paragraph", new JsonObject { ["set"] = set });
    public Task ApplyStyle(string id) => Command("style", new JsonObject { ["id"] = id });
    public Task ApplyStyleChoice(string choice) => Command("style", new JsonObject { ["choice"] = choice });
    public Task ToggleList(string kind) => Command("list", new JsonObject { ["kind"] = kind });
    public Task Indent(int step) => Command("indent", new JsonObject { ["step"] = step });
    public Task AcceptRevisions(bool accept) => Command("revisions", new JsonObject { ["accept"] = accept }, selection: false);
    public Task Bookmark(string operation, string name, string? value = null) =>
        Command("bookmark", new JsonObject { ["op"] = operation, ["name"] = name, ["value"] = value }, selection: operation is "add" or "reference");

    public void GoToBookmark(string id, int offset)
    {
        var paragraph = flat.FirstOrDefault(p => string.Equals(p.Id, id, StringComparison.OrdinalIgnoreCase));
        if (paragraph != null) MoveTo(new Position(paragraph, Math.Clamp(offset, 0, paragraph.Length)), false);
    }

    public async Task UpdateFields()
    {
        if (layout == null || busy || IsCode) return;
        await Flush();
        var pages = new JsonObject();
        foreach (var page in layout.Pages)
        {
            foreach (var placement in page.Placements)
            {
                var id = placement.Box.Paragraph.Id;
                if (!pages.ContainsKey(id)) pages[id] = page.Number;
            }
        }
        await Command("updateFields", new JsonObject { ["pages"] = pages, ["count"] = PageCount }, selection: false);
    }

    public Task ResolveStructure(string id, bool accept) =>
        Command("structure", new JsonObject { ["id"] = id, ["accept"] = accept }, selection: false);

    public Task StopProtection() => Command("stopProtection", new JsonObject(), selection: false);

    public Task FillForm(string id, string value) => Command("fillForm", new JsonObject { ["id"] = id, ["value"] = value }, selection: false);
    public Task TrackChanges(bool on) => Command("trackChanges", new JsonObject { ["on"] = on }, selection: false);
    public Task PageSetup(JsonObject setup) => Command("pageSetup", setup, selection: false);

    public Task InsertTable(int rows, int columns)
    {
        if (doc == null) return Task.CompletedTask;
        var at = Ordered().End;
        return Command("insertTable", new JsonObject
        {
            ["rows"] = rows, ["columns"] = columns, ["at"] = new JsonObject { ["p"] = at.Paragraph.Id, ["o"] = at.Offset },
        }, selection: false);
    }

    public string? CurrentCell => doc == null || IsCode ? null : focus.Paragraph.Cell?.Id;

    public Task TableOperation(string operation)
    {
        var cell = CurrentCell;
        return cell == null ? Task.CompletedTask : Command("table", new JsonObject { ["op"] = operation, ["cell"] = cell, ["endCell"] = anchor.Paragraph.Cell?.Id }, selection: false);
    }

    public async Task InsertPicture(byte[] bytes, string? form = null)
    {
        if (doc == null || busy || IsCode) return;
        double width = 200, height = 150;
        try
        {
            using var stream = new MemoryStream(bytes).AsRandomAccessStream();
            using var bitmap = await Microsoft.Graphics.Canvas.CanvasBitmap.LoadAsync(Microsoft.Graphics.Canvas.CanvasDevice.GetSharedDevice(), stream);
            width = bitmap.SizeInPixels.Width * 0.75;
            height = bitmap.SizeInPixels.Height * 0.75;
            var room = PlacementOf(focus)?.Box.TextWidth / PX ?? 450;
            if (width > room)
            {
                height *= room / width;
                width = room;
            }
        }
        catch
        {
            Failed?.Invoke(Loc.T("Alert.Picture.Failed"));
            return;
        }
        if (form != null)
        {
            await FillForm(form, Convert.ToBase64String(bytes));
            return;
        }
        SettleComposition();
        busy = true;
        try
        {
            await Flush();
            var at = Ordered().End;
            var result = await engine.Call("insertImage", new JsonObject
            {
                ["at"] = new JsonObject { ["p"] = at.Paragraph.Id, ["o"] = at.Offset }, ["width"] = width, ["height"] = height,
            }, bytes);
            if (!result.Ok) Failed?.Invoke(result.Error ?? "");
            await Refresh();
            Edited?.Invoke();
        }
        finally
        {
            busy = false;
        }
    }

    public async Task Undo() => await History("undo");
    public async Task Redo() => await History("redo");

    async Task History(string command)
    {
        if (doc == null || busy) return;
        SettleComposition();
        busy = true;
        try
        {
            await Flush();
            await engine.Call(command);
            await Refresh();
            Edited?.Invoke();
        }
        finally
        {
            busy = false;
        }
    }

    // MARK: - Source code

    async Task Highlight()
    {
        if (doc == null || !doc.IsCode) return;
        var model = doc;
        var result = await engine.Call("highlight", new JsonObject { ["dark"] = dark });
        if (!result.Ok || result.Result.ValueKind != JsonValueKind.Array || model != doc) return;
        var starts = new int[flat.Count];
        var total = 0;
        for (var index = 0; index < flat.Count; index++)
        {
            starts[index] = total;
            total += flat[index].Length + 1;
            flat[index].Tints = null;
        }
        var line = 0;
        foreach (var token in result.Result.EnumerateArray())
        {
            var start = token[0].GetInt32();
            var end = start + token[1].GetInt32();
            var color = Tone.Hex(token[2].GetString());
            while (line < flat.Count - 1 && starts[line + 1] <= start) line++;
            for (var at = line; at < flat.Count && starts[at] < end; at++)
            {
                var from = Math.Max(start, starts[at]) - starts[at];
                var to = Math.Min(end, starts[at] + flat[at].Length) - starts[at];
                if (to > from) (flat[at].Tints ??= new()).Add((from, to - from, color));
            }
        }
        foreach (var paragraph in flat) paragraph.Tints ??= new();
        canvas.Invalidate();
    }

    public void GoToLine(int line)
    {
        if (doc == null) return;
        var paragraph = flat[Math.Clamp(line - 1, 0, flat.Count - 1)];
        MoveTo(new Position(paragraph, 0), false);
        FocusEditor();
    }

    // MARK: - What the selection looks like

    public sealed class Appearance
    {
        public RunLook Run = new();
        public ParagraphLook Paragraph = new();
        public string? StyleId, Label;
        public bool InTable, KeepNext, PageBreakBefore, Link, Change;
    }

    public Appearance? Current()
    {
        if (doc == null || IsCode) return null;
        var (start, end) = Ordered();
        var probe = IsCollapsed ? start.Offset : Math.Min(start.Offset + 1, start.Paragraph.Length);
        var run = start.Paragraph.RunAt(probe);
        var look = doc.Looks[Math.Clamp(run?.Style ?? doc.DefaultRun, 0, doc.Looks.Count - 1)].Clone();
        if (pendingPatch != null)
        {
            foreach (var (key, value) in pendingPatch)
            {
                var on = value?.GetValueKind() == JsonValueKind.True;
                switch (key)
                {
                    case "b": look.Bold = on; break;
                    case "i": look.Italic = on; break;
                    case "u": look.Underline = on ? "single" : null; break;
                    case "x": look.Strike = on ? 1 : 0; break;
                }
            }
        }
        return new Appearance
        {
            Run = look, Paragraph = start.Paragraph.Look, StyleId = start.Paragraph.StyleId, Label = start.Paragraph.Label,
            Link = LinkRange() != null, Change = ChangeAt(start) != null || (!IsCollapsed && SelectionHasChange()),
            InTable = start.Paragraph.Cell != null, KeepNext = start.Paragraph.KeepNext, PageBreakBefore = start.Paragraph.PageBreakBefore,
        };
    }

    // MARK: - Find

    readonly List<(Paragraph Paragraph, int Start, int Length)> matches = new();
    int currentMatch = -1;
    string findQuery = "";

    public int MatchCount => matches.Count;
    public int CurrentMatch => currentMatch;

    public void Find(string query)
    {
        findQuery = query;
        matches.Clear();
        currentMatch = -1;
        if (doc != null && query.Length > 0)
        {
            var compare = CultureInfo.CurrentCulture.CompareInfo;
            foreach (var paragraph in flat)
            {
                var text = paragraph.Text;
                var at = 0;
                while (at < text.Length)
                {
                    // What matches can be longer or shorter than the query, or take no room at all.
                    var found = compare.IndexOf(text.AsSpan(at), query, CompareOptions.IgnoreCase, out var length);
                    if (found < 0) break;
                    at += found;
                    if (length > 0) matches.Add((paragraph, at, length));
                    at += Math.Max(1, length);
                }
            }
        }
        canvas.Invalidate();
    }

    /// Finds the text again after the document changed, staying on the match shown if it is still there.
    void FindAgain()
    {
        if (findQuery.Length == 0) return;
        var shown = currentMatch >= 0 ? matches[currentMatch] : default;
        var had = currentMatch >= 0;
        Find(findQuery);
        if (had) currentMatch = matches.IndexOf(shown);
    }

    public void SelectMatch(int direction)
    {
        if (matches.Count == 0) return;
        if (currentMatch < 0)
        {
            var here = flatIndex.GetValueOrDefault(focus.Paragraph);
            currentMatch = matches.FindIndex(match => flatIndex.GetValueOrDefault(match.Paragraph) > here
                || (match.Paragraph == focus.Paragraph && match.Start >= Ordered().Start.Offset));
            if (currentMatch < 0) currentMatch = 0;
        }
        else
        {
            currentMatch = (currentMatch + direction + matches.Count) % matches.Count;
        }
        var found = matches[currentMatch];
        var kept = currentMatch;
        anchor = new Position(found.Paragraph, found.Start);
        MoveTo(new Position(found.Paragraph, found.Start + found.Length), true);
        currentMatch = kept;
        if (CaretRect(focus) is { } caret)
        {
            scrollY = Math.Max(0, caret.Y * zoom - canvas.ActualHeight / 3);
            UpdateScrollBars();
        }
    }

    public void ReplaceMatch(string query, string replacement)
    {
        if (currentMatch < 0 || currentMatch >= matches.Count || busy) return;
        var found = matches[currentMatch];
        anchor = new Position(found.Paragraph, found.Start);
        focus = new Position(found.Paragraph, found.Start + found.Length);
        newStep = true;
        ReplaceSelection(replacement);
        Find(query);
        SelectMatch(1);
    }

    public int ReplaceAll(string query, string replacement)
    {
        if (busy) return 0;
        Find(query);
        var count = matches.Count;
        newStep = true;
        for (var index = matches.Count - 1; index >= 0; index--)
        {
            var found = matches[index];
            var gone = Remove(found.Paragraph, found.Start, found.Start + found.Length);
            var at = found.Start + found.Length - gone;
            if (replacement.Length > 0) found.Paragraph.Insert(at, replacement, TypingRun(found.Paragraph, at));
        }
        anchor = focus = new Position(focus.Paragraph, Math.Min(focus.Offset, focus.Paragraph.Length));
        Find(query);
        AfterEdit();
        return count;
    }

    void ReplaceSelection(string text)
    {
        DeleteSelection();
        if (text.Length > 0)
        {
            focus.Paragraph.Insert(focus.Offset, text, TypingRun(focus.Paragraph, focus.Offset));
            anchor = focus = new Position(focus.Paragraph, focus.Offset + text.Length);
        }
        AfterEdit();
    }

    void DrawMatches(Microsoft.Graphics.Canvas.CanvasDrawingSession session, Placement placement)
    {
        var box = placement.Box;
        var color = dark ? Color.FromArgb(110, 0xFF, 0xD5, 0x4F) : Color.FromArgb(150, 0xFF, 0xE0, 0x66);
        foreach (var match in matches)
        {
            if (match.Paragraph != box.Paragraph) continue;
            foreach (var bounds in box.Regions(match.Start, match.Start + match.Length))
            {
                var y = placement.Top - box.LineTop[placement.FirstLine] + (float)bounds.Y;
                if (y < placement.Top - 1 || y > placement.Bottom) continue;
                session.FillRectangle(placement.X + box.TextX + (float)bounds.X, y, (float)bounds.Width, (float)bounds.Height, color);
            }
        }
    }
}
