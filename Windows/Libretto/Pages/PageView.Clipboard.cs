using System.Net;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Graphics.Canvas;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;
using Windows.UI;

namespace Libretto.Pages;

public sealed partial class PageView
{
    public string SelectedText
    {
        get
        {
            if (doc == null || IsCollapsed) return "";
            var (start, end) = Ordered();
            var first = flatIndex[start.Paragraph];
            var last = flatIndex[end.Paragraph];
            var builder = new StringBuilder();
            for (var index = first; index <= last; index++)
            {
                var from = index == first ? start.Offset : 0;
                var to = index == last ? end.Offset : flat[index].Length;
                foreach (var (run, text) in Pieces(flat[index], from, to))
                {
                    if (run.Revision == "del") continue;
                    builder.Append(run.Kind switch { RunKind.Text or RunKind.Token => text, RunKind.Tab => "\t", RunKind.Break => "\n", _ => "" });
                }
                if (index < last) builder.Append("\r\n");
            }
            return builder.ToString();
        }
    }

    /// The runs between two offsets of a paragraph, each with the part of its text that falls between them.
    static IEnumerable<(Run Run, string Text)> Pieces(Paragraph paragraph, int from, int to)
    {
        var offset = 0;
        foreach (var run in paragraph.Runs)
        {
            var end = offset + run.Length;
            if (end > from && offset < to && run.Length > 0)
            {
                var text = run.Kind is RunKind.Text or RunKind.Token ? run.Text[Math.Max(0, from - offset)..Math.Min(run.Length, to - offset)] : "";
                yield return (run, text);
            }
            offset = end;
        }
    }

    /// The selection as other apps read formatted text.
    string SelectedHtml()
    {
        var (start, end) = Ordered();
        var first = flatIndex[start.Paragraph];
        var last = flatIndex[end.Paragraph];
        var builder = new StringBuilder();
        string? list = null;
        for (var index = first; index <= last; index++)
        {
            var paragraph = flat[index];
            var from = index == first ? start.Offset : 0;
            var to = index == last ? end.Offset : paragraph.Length;
            var whole = first != last;
            // Numbered when the label counts, bulleted when it is a mark.
            var item = !whole || paragraph.Label is not { Length: > 0 } label ? null : label.Any(char.IsLetterOrDigit) ? "ol" : "ul";
            if (item != list)
            {
                if (list != null) builder.Append("</").Append(list).Append('>');
                if (item != null) builder.Append('<').Append(item).Append('>');
                list = item;
            }
            if (whole)
            {
                builder.Append(item != null ? "<li" : "<p").Append(" style=\"margin:0;text-align:").Append(paragraph.Look.Align);
                if (paragraph.Look.Background is { } shade) builder.Append(";background-color:").Append(Css(shade.Light));
                string Points(double value) => value.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) + "pt";
                if (item == null)
                {
                    if (paragraph.Look.Left != 0) builder.Append(";margin-left:").Append(Points(paragraph.Look.Left));
                    if (paragraph.Look.Right != 0) builder.Append(";margin-right:").Append(Points(paragraph.Look.Right));
                    if (paragraph.Look.First != 0) builder.Append(";text-indent:").Append(Points(paragraph.Look.First));
                }
                foreach (var (side, edge) in paragraph.Look.Borders ?? new())
                {
                    var name = side switch { 't' => "top", 'b' => "bottom", 'l' => "left", _ => "right" };
                    builder.Append(";border-").Append(name).Append(':').Append(Points(edge.Width)).Append(' ').Append(edge.Style).Append(' ').Append(Css(edge.Color.Light))
                        .Append(";padding-").Append(name).Append(':').Append(Points(edge.Space));
                }
                builder.Append("\">");
            }
            foreach (var (run, text) in Pieces(paragraph, from, to))
            {
                if (run.Revision == "del") continue;
                if (run.Kind == RunKind.Break) { builder.Append("<br>"); continue; }
                if (run.Kind is not (RunKind.Text or RunKind.Token or RunKind.Tab)) continue;
                var look = doc!.Looks[Math.Clamp(run.Style, 0, doc.Looks.Count - 1)];
                var style = new StringBuilder();
                if (look.Stack?.Split(',')[0].Trim().Trim('"') is { Length: > 0 } family) style.Append("font-family:'").Append(family.Replace("'", "")).Append("';");
                style.Append("font-size:").Append(look.Size.ToString(System.Globalization.CultureInfo.InvariantCulture)).Append("pt;");
                if (look.Bold) style.Append("font-weight:bold;");
                if (look.Italic) style.Append("font-style:italic;");
                if (look.Underline != null || look.Strike > 0)
                {
                    style.Append("text-decoration:").Append(look.Underline != null ? "underline " : "").Append(look.Strike > 0 ? "line-through" : "").Append(';');
                }
                if (look.Color is { } color) style.Append("color:").Append(Css(color.Light)).Append(';');
                if (look.Highlight is { } highlight) style.Append("background-color:").Append(Css(highlight.Light)).Append(';');
                if (look.Vertical != null) style.Append("vertical-align:").Append(look.Vertical).Append(';');
                if (run.Link != null) builder.Append("<a href=\"").Append(WebUtility.HtmlEncode(run.Link)).Append("\">");
                builder.Append("<span style=\"").Append(style).Append("\">")
                    .Append(run.Kind == RunKind.Tab ? "&#9;" : WebUtility.HtmlEncode(text)).Append("</span>");
                if (run.Link != null) builder.Append("</a>");
            }
            if (whole) builder.Append(item != null ? "</li>" : "</p>");
        }
        if (list != null) builder.Append("</").Append(list).Append('>');
        return builder.ToString();
    }

    static string Css(Color color) => $"#{color.R:X2}{color.G:X2}{color.B:X2}";

    public void Copy()
    {
        var text = SelectedText;
        if (text.Length == 0) return;
        var package = new DataPackage();
        package.SetText(text);
        if (!IsCode)
        {
            try
            {
                package.SetHtmlFormat(HtmlFormatHelper.CreateHtmlFormat(SelectedHtml()));
            }
            catch
            {
            }
        }
        Clipboard.SetContent(package);
        try
        {
            Clipboard.Flush();
        }
        catch
        {
        }
    }

    public void Cut()
    {
        if (IsCollapsed || busy) return;
        Copy();
        SettleComposition();
        DeleteSelection();
        newStep = true;
        AfterEdit();
    }

    /// Pastes what the clipboard holds: formatted text in its own look, a picture, or text in the look of where it lands.
    public async Task Paste(bool plain = false)
    {
        if (doc == null || busy) return;
        try
        {
            var content = Clipboard.GetContent();
            if (!IsCode && !plain && content.Contains(StandardDataFormats.Html))
            {
                var fragment = HtmlFormatHelper.GetStaticFragment(await content.GetHtmlFormatAsync());
                var paragraphs = HtmlReader.Read(fragment);
                if (paragraphs.Any(paragraph => paragraph.Any(piece => piece.Text.Trim().Length > 0)))
                {
                    await InsertFormatted(paragraphs);
                    return;
                }
            }
            if (content.Contains(StandardDataFormats.Text))
            {
                var text = await content.GetTextAsync();
                if (IsCode) text = text.TrimEnd('\0');
                newStep = true;
                InsertText(text);
                return;
            }
            if (!IsCode && content.Contains(StandardDataFormats.Bitmap))
            {
                var reference = await content.GetBitmapAsync();
                using var source = await reference.OpenReadAsync();
                using var bitmap = await CanvasBitmap.LoadAsync(CanvasDevice.GetSharedDevice(), source);
                using var encoded = new InMemoryRandomAccessStream();
                await bitmap.SaveAsync(encoded, CanvasBitmapFileFormat.Png);
                var bytes = new byte[encoded.Size];
                encoded.Seek(0);
                await encoded.ReadAsync(bytes.AsBuffer(), (uint)bytes.Length, InputStreamOptions.None);
                await InsertPicture(bytes);
            }
        }
        catch
        {
            Failed?.Invoke(Loc.T("Windows.Paste.Failed"));
        }
    }

    async Task InsertFormatted(List<HtmlReader.Passage> paragraphs)
    {
        SettleComposition();
        DeleteSelection();
        var paragraph = focus.Paragraph;
        var offset = focus.Offset;
        // Each piece starts from the text it lands in, not from the piece before it.
        var template = paragraph.RunAt(offset)?.Clone() ?? new Run { Style = doc!.DefaultRun };
        // The paragraph each pasted one ends up in. One pasted whole takes the alignment, list and shading it came with.
        var holders = new string?[paragraphs.Count];
        var startsWhole = offset == 0;
        template.Revision = template.RevisionAuthor = template.Track = null;
        for (var index = 0; index < paragraphs.Count; index++)
        {
            if (index > 0)
            {
                paragraph = Split(paragraph, offset);
                offset = 0;
                var container = paragraph.Container!;
                holders[index - 1] = index > 1 || startsWhole ? container[container.IndexOf(paragraph) - 1].Id : null;
            }
            foreach (var piece in paragraphs[index])
            {
                var run = template.Clone();
                run.Picture = null;
                run.TokenText = null;
                run.Kind = piece.Tab ? RunKind.Tab : piece.Break ? RunKind.Break : RunKind.Text;
                run.Text = run.Kind == RunKind.Text ? piece.Text : "";
                if (run.Kind == RunKind.Text && run.Text.Length == 0) continue;
                Dress(run, piece);
                run.Link = piece.Link;
                run.LinkChanged = true;
                if (Tracking) MarkInserted(run);
                paragraph.InsertRun(offset, run);
                offset += run.Length;
            }
        }
        if (paragraphs.Count > 1) Index();
        if (paragraphs.Count > 1 && offset == paragraph.Length) holders[^1] = paragraph.Id;
        pendingPatch = null;
        newStep = true;
        anchor = focus = new Position(paragraph, offset);
        AfterEdit(sync: false);
        // The engine draws what was pasted in the document's own fonts and colours.
        busy = true;
        try
        {
            await Flush();
            await Refresh();
            if (await DressParagraphs(paragraphs, holders)) await Refresh();
            Edited?.Invoke();
        }
        finally
        {
            busy = false;
        }
    }

    /// Gives pasted paragraphs the alignment, list and shading they came with, a stretch of like ones at a time.
    async Task<bool> DressParagraphs(List<HtmlReader.Passage> paragraphs, string?[] holders)
    {
        var changed = false;
        var index = 0;
        while (index < paragraphs.Count)
        {
            var passage = paragraphs[index];
            var last = index;
            while (last + 1 < paragraphs.Count && holders[last + 1] != null && holders[index] != null
                && paragraphs[last + 1].Align == passage.Align && paragraphs[last + 1].List == passage.List && paragraphs[last + 1].Shade == passage.Shade
                && paragraphs[last + 1].Left == passage.Left && paragraphs[last + 1].Right == passage.Right && paragraphs[last + 1].First == passage.First
                && paragraphs[last + 1].Borders == passage.Borders) last++;
            var from = holders[index] == null ? null : flat.FirstOrDefault(paragraph => paragraph.Id == holders[index]);
            var to = holders[last] == null ? null : flat.FirstOrDefault(paragraph => paragraph.Id == holders[last]);
            index = last + 1;
            if (from == null || to == null) continue;
            JsonObject Range() => new()
            {
                ["a"] = new JsonObject { ["p"] = from.Id, ["o"] = 0 }, ["f"] = new JsonObject { ["p"] = to.Id, ["o"] = to.Length },
            };
            var stretch = flat.Skip(flatIndex[from]).Take(flatIndex[to] - flatIndex[from] + 1).ToList();
            // What the source left unsaid is plain, not whatever the paragraph split here had.
            var set = new JsonObject();
            var align = passage.Align ?? "left";
            if (stretch.Any(paragraph => paragraph.Look.Align != (align == "both" ? "justify" : align))) set["align"] = align;
            if (stretch.Any(paragraph => paragraph.Look.Background?.Light != passage.Shade)) set["shading"] = passage.Shade is { } shade ? Css(shade)[1..] : null;
            if (passage.List == null)
            {
                if (stretch.Any(paragraph => paragraph.Look.Left != (passage.Left ?? 0))) set["left"] = passage.Left;
                if (stretch.Any(paragraph => paragraph.Look.Right != (passage.Right ?? 0))) set["right"] = passage.Right;
                if (stretch.Any(paragraph => paragraph.Look.First != (passage.First ?? 0))) set["first"] = passage.First;
            }
            if (passage.Borders == null && stretch.Any(paragraph => paragraph.Look.Borders is { Count: > 0 })) set["borders"] = new JsonObject();
            if (passage.Borders != null)
            {
                var sides = new JsonObject();
                foreach (var edge in passage.Borders.Split('|'))
                {
                    var parts = edge.Split(':');
                    sides[parts[0]] = new JsonObject
                    {
                        ["w"] = double.Parse(parts[1], System.Globalization.CultureInfo.InvariantCulture), ["c"] = parts[2],
                        ["p"] = double.Parse(parts[3], System.Globalization.CultureInfo.InvariantCulture), ["s"] = parts[4],
                    };
                }
                set["borders"] = sides;
            }
            if (set.Count > 0)
            {
                var arguments = Range();
                arguments["set"] = set;
                changed |= (await engine.Call("paragraph", arguments)).Ok;
            }
            // Listing is a toggle on the first paragraph's kind, so like paragraphs go together: out of a list, or into the other kind.
            static string? Kind(Paragraph paragraph) => paragraph.Label is not { Length: > 0 } label ? null : label.Any(char.IsLetterOrDigit) ? "numbered" : "bulleted";
            for (var at = 0; at < stretch.Count;)
            {
                var kind = Kind(stretch[at]);
                var until = at;
                while (until + 1 < stretch.Count && Kind(stretch[until + 1]) == kind) until++;
                if (kind != passage.List)
                {
                    changed |= (await engine.Call("list", new JsonObject
                    {
                        ["kind"] = passage.List ?? kind,
                        ["a"] = new JsonObject { ["p"] = stretch[at].Id, ["o"] = 0 }, ["f"] = new JsonObject { ["p"] = stretch[until].Id, ["o"] = stretch[until].Length },
                    })).Ok;
                }
                at = until + 1;
            }
        }
        return changed;
    }

    /// Gives a run the look a pasted piece came in, for the engine and, until it draws it, for here.
    void Dress(Run run, HtmlReader.Piece piece)
    {
        var look = doc!.Looks[Math.Clamp(run.Style, 0, doc.Looks.Count - 1)].Clone();
        var patch = run.Patch ?? new JsonObject();
        if (piece.Bold is { } bold) { patch["b"] = bold; look.Bold = bold; }
        if (piece.Italic is { } italic) { patch["i"] = italic; look.Italic = italic; }
        if (piece.Underline is { } underline) { patch["u"] = underline; look.Underline = underline ? "single" : null; }
        if (piece.Strike is { } strike) { patch["x"] = strike; look.Strike = strike ? 1 : 0; }
        if (piece.Vertical != null) { patch["v"] = piece.Vertical == "super" ? "superscript" : "subscript"; look.Vertical = piece.Vertical; }
        if (piece.Family != null) { patch["f"] = piece.Family; look.Stack = piece.Family; look.Family = Fonts.Resolve(piece.Family) ?? look.Family; }
        if (piece.Size is { } size) { patch["z"] = (int)Math.Round(size * 2); look.Size = size; }
        if (piece.Color is { } color) { patch["c"] = Css(color)[1..]; look.Color = new Tone(color, color); }
        if (piece.Highlight != null)
        {
            patch["hl"] = piece.Highlight;
            if (HtmlReader.Highlights.TryGetValue(piece.Highlight, out var fill)) look.Highlight = new Tone(fill, fill);
        }
        if (patch.Count > 0) run.Patch = patch;
        run.Style = doc.LookIndex(look);
    }
}

/// Reads the formatted text other apps put on the clipboard: paragraphs of text, each piece with the look it says it has.
static class HtmlReader
{
    public sealed class Piece
    {
        public string Text = "";
        public bool Tab, Break;
        public bool? Bold, Italic, Underline, Strike;
        public string? Vertical, Family, Link, Highlight;
        public double? Size;
        public Color? Color;
    }

    /// A paragraph of pieces, with what its block said of the paragraph itself.
    public sealed class Passage : List<Piece>
    {
        /// "left", "center", "right" or "both"; "bulleted" or "numbered".
        public string? Align, List;
        public Color? Shade;
        /// Indents in points; borders as "side:width:hex:space:style" joined by bars.
        public double? Left, Right, First;
        public string? Borders;
    }

    readonly record struct Look(bool? Bold, bool? Italic, bool? Underline, bool? Strike, string? Vertical, string? Family, string? Link, string? Highlight, double? Size, Color? Color, bool Pre)
    {
        public string? Align { get; init; }
        public string? List { get; init; }
        public Color? Shade { get; init; }
        public double? Left { get; init; }
        public double? Right { get; init; }
        public double? First { get; init; }
        public string? Borders { get; init; }
    }

    public static readonly Dictionary<string, Color> Highlights = new()
    {
        ["yellow"] = Tone.Hex("FFFF00"), ["green"] = Tone.Hex("00FF00"), ["cyan"] = Tone.Hex("00FFFF"), ["magenta"] = Tone.Hex("FF00FF"),
        ["blue"] = Tone.Hex("0000FF"), ["red"] = Tone.Hex("FF0000"), ["darkYellow"] = Tone.Hex("808000"), ["lightGray"] = Tone.Hex("C0C0C0"),
    };

    static readonly HashSet<string> Blocks = new(StringComparer.OrdinalIgnoreCase)
    {
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr", "blockquote", "pre", "table", "ul", "ol", "section", "article", "header", "footer", "dd", "dt",
    };
    static readonly HashSet<string> Skipped = new(StringComparer.OrdinalIgnoreCase) { "script", "style", "head", "title", "noscript", "template" };
    static readonly HashSet<string> Empty = new(StringComparer.OrdinalIgnoreCase) { "br", "img", "hr", "meta", "link", "input", "col", "wbr" };
    static readonly HashSet<string> Generic = new(StringComparer.OrdinalIgnoreCase)
    {
        "serif", "sans-serif", "monospace", "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif", "ui-serif", "ui-monospace", "inherit", "initial", "cursive", "fantasy",
    };
    static readonly Dictionary<string, string> Named = new(StringComparer.OrdinalIgnoreCase)
    {
        ["black"] = "000000", ["white"] = "FFFFFF", ["red"] = "FF0000", ["green"] = "008000", ["blue"] = "0000FF", ["yellow"] = "FFFF00",
        ["gray"] = "808080", ["grey"] = "808080", ["orange"] = "FFA500", ["purple"] = "800080", ["navy"] = "000080", ["teal"] = "008080",
        ["maroon"] = "800000", ["silver"] = "C0C0C0", ["lime"] = "00FF00", ["aqua"] = "00FFFF", ["cyan"] = "00FFFF", ["fuchsia"] = "FF00FF", ["magenta"] = "FF00FF",
    };

    public static List<Passage> Read(string html)
    {
        var paragraphs = new List<Passage> { new() };
        var stack = new List<(string Tag, Look Look)>();
        var look = new Look();
        var skipping = 0;
        var pendingSpace = false;
        var index = 0;

        void Break()
        {
            pendingSpace = false;
            if (paragraphs[^1].Count > 0) paragraphs.Add(new());
        }

        void Add(Piece piece)
        {
            piece.Bold = look.Bold;
            piece.Italic = look.Italic;
            piece.Underline = look.Underline;
            piece.Strike = look.Strike;
            piece.Vertical = look.Vertical;
            piece.Family = look.Family;
            piece.Link = look.Link;
            piece.Highlight = look.Highlight;
            piece.Size = look.Size;
            piece.Color = look.Color;
            if (paragraphs[^1].Count == 0)
            {
                paragraphs[^1].Align = look.Align;
                paragraphs[^1].List = look.List;
                paragraphs[^1].Shade = look.Shade;
                paragraphs[^1].Left = look.Left;
                paragraphs[^1].Right = look.Right;
                paragraphs[^1].First = look.First;
                paragraphs[^1].Borders = look.Borders;
            }
            paragraphs[^1].Add(piece);
        }

        void Text(string raw)
        {
            var text = WebUtility.HtmlDecode(raw);
            if (look.Pre)
            {
                var lines = text.Replace("\r\n", "\n").Split('\n');
                for (var line = 0; line < lines.Length; line++)
                {
                    if (line > 0) Add(new Piece { Break = true });
                    if (lines[line].Length > 0) Add(new Piece { Text = lines[line] });
                }
                return;
            }
            var builder = new StringBuilder();
            foreach (var character in text)
            {
                if (character is ' ' or '\n' or '\r' or '\t' or '\f')
                {
                    pendingSpace = true;
                    continue;
                }
                if (pendingSpace && (builder.Length > 0 || paragraphs[^1].Count > 0)) builder.Append(' ');
                pendingSpace = false;
                builder.Append(character == '\u00A0' ? ' ' : character);
            }
            if (builder.Length > 0) Add(new Piece { Text = builder.ToString() });
        }

        while (index < html.Length)
        {
            var open = html.IndexOf('<', index);
            if (open < 0)
            {
                if (skipping == 0) Text(html[index..]);
                break;
            }
            if (open > index && skipping == 0) Text(html[index..open]);
            if (string.CompareOrdinal(html, open, "<!--", 0, 4) == 0)
            {
                var close = html.IndexOf("-->", open + 4, StringComparison.Ordinal);
                index = close < 0 ? html.Length : close + 3;
                continue;
            }
            var end = html.IndexOf('>', open + 1);
            if (end < 0) break;
            var tag = html[(open + 1)..end];
            index = end + 1;
            if (tag.Length == 0 || tag[0] is '!' or '?') continue;
            var closing = tag[0] == '/';
            var body = closing ? tag[1..] : tag.TrimEnd('/');
            var nameEnd = 0;
            while (nameEnd < body.Length && !char.IsWhiteSpace(body[nameEnd])) nameEnd++;
            var name = body[..nameEnd].ToLowerInvariant();
            if (name.Length == 0) continue;

            if (closing)
            {
                var at = stack.FindLastIndex(entry => entry.Tag == name);
                if (at < 0) continue;
                for (var popped = stack.Count - 1; popped >= at; popped--) if (Skipped.Contains(stack[popped].Tag)) skipping--;
                look = stack[at].Look;
                stack.RemoveRange(at, stack.Count - at);
                if (Blocks.Contains(name)) Break();
                continue;
            }

            var attributes = Attributes(body[nameEnd..]);
            if (name == "br")
            {
                if (skipping == 0) Add(new Piece { Break = true });
                pendingSpace = false;
                continue;
            }
            if (Blocks.Contains(name)) Break();
            if (name is "td" or "th" && skipping == 0 && paragraphs[^1].Count > 0) Add(new Piece { Tab = true });
            if (Empty.Contains(name) || tag.EndsWith('/')) continue;
            stack.Add((name, look));
            if (Skipped.Contains(name)) skipping++;
            look = name switch
            {
                "ul" or "menu" => look with { List = "bulleted" },
                "ol" => look with { List = "numbered" },
                "center" => look with { Align = "center" },
                "b" or "strong" => look with { Bold = true },
                "i" or "em" or "cite" or "var" => look with { Italic = true },
                "u" or "ins" => look with { Underline = true },
                "s" or "strike" or "del" => look with { Strike = true },
                "sup" => look with { Vertical = "super" },
                "sub" => look with { Vertical = "sub" },
                "code" or "tt" or "kbd" or "samp" => look with { Family = "Consolas" },
                "pre" => look with { Family = "Consolas", Pre = true },
                "h1" => look with { Bold = true, Size = 20 },
                "h2" => look with { Bold = true, Size = 16 },
                "h3" => look with { Bold = true, Size = 14 },
                "h4" or "h5" or "h6" => look with { Bold = true },
                "a" when attributes.TryGetValue("href", out var href) && Usable(href) => look with { Link = href },
                _ => look,
            };
            if (name == "font")
            {
                if (attributes.TryGetValue("color", out var fontColor) && ParseColor(fontColor) is { } parsed) look = look with { Color = parsed };
                if (attributes.TryGetValue("face", out var face) && FirstFamily(face) is { } family) look = look with { Family = family };
            }
            var highlight = look.Highlight;
            if (attributes.TryGetValue("style", out var style)) look = Styled(look, style);
            if (Blocks.Contains(name) && attributes.TryGetValue("align", out var side) && Aligned(side) is { } aligned) look = look with { Align = aligned };
            // A paragraph's own background is its shading, not a highlight on its text.
            if (name is "p" or "li" or "blockquote" or "h1" or "h2" or "h3" or "h4" or "h5" or "h6" && style != null)
            {
                var edges = new SortedDictionary<char, (double Width, Color Color, string Style)>();
                var pads = new Dictionary<char, double>();
                foreach (var declaration in style.Split(';'))
                {
                    var colon = declaration.IndexOf(':');
                    if (colon < 0) continue;
                    var key = declaration[..colon].Trim().ToLowerInvariant();
                    var value = declaration[(colon + 1)..].Trim();
                    switch (key)
                    {
                        case "background-color" or "background":
                            if (ParseColor(value) is { } fill && fill != Tone.Hex("FFFFFF")) look = look with { Shade = fill, Highlight = highlight };
                            break;
                        case "margin-left": look = look with { Left = Length(value) ?? look.Left }; break;
                        case "margin-right": look = look with { Right = Length(value) ?? look.Right }; break;
                        case "text-indent": look = look with { First = Length(value) ?? look.First }; break;
                        case "border" or "border-top" or "border-bottom" or "border-left" or "border-right":
                            foreach (var which in key.Length == 6 ? "tblr" : key[7..8])
                            {
                                if (Edge(value) is { } edge) edges[which] = edge;
                                else edges.Remove(which);
                            }
                            break;
                        case "padding" or "padding-top" or "padding-bottom" or "padding-left" or "padding-right":
                            if (Length(value.Split(' ')[0]) is { } pad) foreach (var which in key.Length == 7 ? "tblr" : key[8..9]) pads[which] = pad;
                            break;
                    }
                }
                if (edges.Count > 0)
                {
                    var number = System.Globalization.CultureInfo.InvariantCulture;
                    look = look with
                    {
                        Borders = string.Join('|', edges.Select(edge =>
                            $"{edge.Key}:{edge.Value.Width.ToString("0.##", number)}:{edge.Value.Color.R:X2}{edge.Value.Color.G:X2}{edge.Value.Color.B:X2}:{Math.Round(pads.GetValueOrDefault(edge.Key, 1)).ToString(number)}:{edge.Value.Style}")),
                    };
                }
            }
        }
        while (paragraphs.Count > 1 && paragraphs[^1].Count == 0) paragraphs.RemoveAt(paragraphs.Count - 1);
        foreach (var paragraph in paragraphs)
        {
            while (paragraph.Count > 0 && paragraph[^1].Break) paragraph.RemoveAt(paragraph.Count - 1);
        }
        return paragraphs;
    }

    static bool Usable(string href) =>
        href.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || href.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
        || href.StartsWith("mailto:", StringComparison.OrdinalIgnoreCase) || href.StartsWith('#');

    static Dictionary<string, string> Attributes(string text)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var index = 0;
        while (index < text.Length)
        {
            while (index < text.Length && (char.IsWhiteSpace(text[index]) || text[index] == '/')) index++;
            var start = index;
            while (index < text.Length && text[index] != '=' && !char.IsWhiteSpace(text[index])) index++;
            var name = text[start..index];
            if (name.Length == 0) break;
            while (index < text.Length && char.IsWhiteSpace(text[index])) index++;
            if (index >= text.Length || text[index] != '=')
            {
                result.TryAdd(name, "");
                continue;
            }
            index++;
            while (index < text.Length && char.IsWhiteSpace(text[index])) index++;
            string value;
            if (index < text.Length && text[index] is '"' or '\'')
            {
                var quote = text[index];
                var close = text.IndexOf(quote, index + 1);
                if (close < 0) close = text.Length;
                value = text[(index + 1)..close];
                index = Math.Min(text.Length, close + 1);
            }
            else
            {
                start = index;
                while (index < text.Length && !char.IsWhiteSpace(text[index])) index++;
                value = text[start..index];
            }
            result.TryAdd(name, WebUtility.HtmlDecode(value));
        }
        return result;
    }

    /// A CSS length in points.
    static double? Length(string value)
    {
        var lower = value.Trim().ToLowerInvariant();
        if (lower == "0") return 0;
        if (lower.Length < 3) return null;
        var scale = lower[^2..] switch { "pt" => 1, "px" => 0.75, "in" => 72, "cm" => 72 / 2.54, "mm" => 72 / 25.4, "pc" => 12, _ => 0.0 };
        if (scale == 0 || !double.TryParse(lower[..^2], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var number)) return null;
        return Math.Round(number * scale * 20) / 20;
    }

    /// A border's width and colour from "1pt solid #336"; nothing where it draws no line.
    static (double Width, Color Color, string Style)? Edge(string value)
    {
        var style = "solid";
        double? width = null;
        var rest = new List<string>();
        foreach (var word in value.Split(' ', StringSplitOptions.RemoveEmptyEntries))
        {
            var lower = word.ToLowerInvariant();
            if (lower is "none" or "hidden") return null;
            if (lower is "solid" or "dashed" or "dotted" or "double") { style = lower; continue; }
            if (lower is "groove" or "ridge" or "inset" or "outset") continue;
            if (width == null && (lower switch { "thin" => 0.75, "medium" => 2.25, "thick" => 3.75, _ => Length(lower) }) is { } found) width = found;
            else rest.Add(word);
        }
        if (width is null or <= 0) return null;
        return (Math.Clamp(width.Value, 0.25, 12), (rest.Count > 0 ? ParseColor(string.Join(' ', rest)) : null) ?? Tone.Hex("000000"), style);
    }

    static string? Aligned(string value) => value.Trim().ToLowerInvariant() switch
    {
        "left" or "start" => "left", "center" => "center", "right" or "end" => "right", "justify" => "both", _ => null,
    };

    static Look Styled(Look look, string style)
    {
        foreach (var declaration in style.Split(';'))
        {
            var colon = declaration.IndexOf(':');
            if (colon < 0) continue;
            var key = declaration[..colon].Trim().ToLowerInvariant();
            var value = declaration[(colon + 1)..].Trim();
            var lower = value.ToLowerInvariant();
            switch (key)
            {
                case "text-align":
                    if (Aligned(lower) is { } aligned) look = look with { Align = aligned };
                    break;
                case "font-weight":
                    if (lower is "bold" or "bolder") look = look with { Bold = true };
                    else if (lower is "normal" or "lighter") look = look with { Bold = false };
                    else if (int.TryParse(lower, out var weight)) look = look with { Bold = weight >= 600 };
                    break;
                case "font-style":
                    look = look with { Italic = lower is "italic" or "oblique" };
                    break;
                case "text-decoration" or "text-decoration-line":
                    if (lower.Contains("underline")) look = look with { Underline = true };
                    if (lower.Contains("line-through")) look = look with { Strike = true };
                    if (lower.StartsWith("none")) look = look with { Underline = false, Strike = false };
                    break;
                case "color":
                    if (ParseColor(value) is { } color) look = look with { Color = color };
                    break;
                case "background" or "background-color":
                    if (ParseColor(value) is { } fill && Highlights.FirstOrDefault(entry => entry.Value == fill) is { Key: { } named }) look = look with { Highlight = named };
                    break;
                case "font-size":
                    if (lower.EndsWith("pt") && double.TryParse(lower[..^2], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var points)) look = look with { Size = Math.Clamp(points, 1, 192) };
                    else if (lower.EndsWith("px") && double.TryParse(lower[..^2], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var pixels)) look = look with { Size = Math.Clamp(Math.Round(pixels * 0.75 * 2) / 2, 1, 192) };
                    break;
                case "font-family":
                    if (FirstFamily(value) is { } family) look = look with { Family = family };
                    break;
                case "vertical-align":
                    if (lower is "super" or "sub") look = look with { Vertical = lower };
                    break;
                case "white-space":
                    look = look with { Pre = lower.StartsWith("pre") };
                    break;
            }
        }
        return look;
    }

    static string? FirstFamily(string value)
    {
        foreach (var part in value.Split(','))
        {
            var name = part.Trim().Trim('"', '\'');
            if (name.Length > 0 && !Generic.Contains(name) && !name.StartsWith("var(")) return name;
        }
        return null;
    }

    static Color? ParseColor(string value)
    {
        var text = value.Trim();
        if (Named.TryGetValue(text, out var named)) return Tone.Hex(named);
        if (text.StartsWith('#'))
        {
            var hex = text[1..];
            if (hex.Length == 3) hex = string.Concat(hex.Select(digit => $"{digit}{digit}"));
            if (hex.Length >= 6 && hex[..6].All(Uri.IsHexDigit)) return Tone.Hex(hex[..6]);
            return null;
        }
        if (text.StartsWith("rgb", StringComparison.OrdinalIgnoreCase))
        {
            var open = text.IndexOf('(');
            var close = text.IndexOf(')');
            if (open < 0 || close < open) return null;
            var parts = text[(open + 1)..close].Split(new[] { ',', ' ', '/' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 3) return null;
            var channels = new byte[3];
            for (var index = 0; index < 3; index++)
            {
                if (!double.TryParse(parts[index].TrimEnd('%'), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var channel)) return null;
                channels[index] = (byte)Math.Clamp(parts[index].EndsWith('%') ? channel * 2.55 : channel, 0, 255);
            }
            if (parts.Length > 3 && double.TryParse(parts[3], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var alpha) && alpha == 0) return null;
            return Color.FromArgb(255, channels[0], channels[1], channels[2]);
        }
        return null;
    }
}
