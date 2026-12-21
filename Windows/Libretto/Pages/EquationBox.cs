using System.Text.Json;

namespace Libretto.Pages;

sealed class EquationBox
{
    public readonly record struct Mark(string Text, float X, float Y, float Width, float Height, float Size, bool Italic, float ScaleX = 1, float ScaleY = 1, float Diagonal = 0);
    public readonly List<Mark> Marks = new();
    public float Width, Above, Below;
    public float Height => Above + Below;

    void Place(EquationBox part, float x, float baseline)
    {
        Width = Math.Max(Width, x + part.Width);
        Above = Math.Max(Above, part.Above - baseline);
        Below = Math.Max(Below, part.Below + baseline);
        foreach (var mark in part.Marks) Marks.Add(mark with { X = x + mark.X, Y = baseline + mark.Y });
    }

    void Rule(float x, float y, float w, float h) => Marks.Add(new("", x, y, w, h, 0, false));

    EquationBox Scale(float x, float y)
    {
        Width *= x;
        Above *= y;
        Below *= y;
        for (int i = 0; i < Marks.Count; i++)
        {
            var m = Marks[i];
            Marks[i] = m with { X = m.X * x, Y = m.Y * y, Width = m.Width * x, Height = m.Height * y,
                ScaleX = m.ScaleX * x, ScaleY = m.ScaleY * y, Diagonal = m.Diagonal * Math.Min(x, y) };
        }
        return this;
    }

    static EquationBox Row(IEnumerable<EquationBox> parts)
    {
        var result = new EquationBox();
        foreach (var part in parts) result.Place(part, result.Width, 0);
        return result;
    }

    static string Kind(JsonElement node) => node.GetProperty("k").GetString()!;
    static JsonElement[] Children(JsonElement node) => node.TryGetProperty("c", out var children) ? children.EnumerateArray().ToArray() : [];
    static string? Property(JsonElement node, string key) =>
        node.TryGetProperty("p", out var props) && props.TryGetProperty(key, out var value) ? value.GetString() : null;
    static bool On(JsonElement node, string key) => Property(node, key) is not (null or "0" or "false" or "off");
    static string Text(JsonElement run) => run.TryGetProperty("glyphs", out var glyphs) ? glyphs.GetString()! : string.Concat(Children(run).Select(c => c.TryGetProperty("t", out var t) ? t.GetString() : ""));

    public delegate (float Width, float Above, float Below) Measure(string text, float size, bool italic);

    public static EquationBox Layout(JsonElement root, float size, float width, float height, Measure measure)
    {
        bool display = Kind(root) == "oMathPara";
        var box = display ? Display() : Build(root, size);
        float scale = Math.Min(1, Math.Min(width / Math.Max(1, box.Width), height / Math.Max(1, box.Height)));
        return box.Scale(scale, scale);

        EquationBox Glyph(string text, float em, bool italic = false)
        {
            if (text.Length == 0) return new();
            var (w, a, b) = measure(text, em, italic);
            var glyph = new EquationBox { Width = w, Above = a, Below = b };
            glyph.Marks.Add(new(text, 0, -a, w, a + b, em, italic));
            return glyph;
        }

        EquationBox Run(JsonElement run, string text, float em, bool normal = false)
        {
            bool upright = normal || On(run, "nor") || On(run, "lit") || run.TryGetProperty("glyphs", out _) || Property(run, "sty") is "p" or "b";
            return Row(System.Text.RegularExpressions.Regex.Matches(text, @"\p{L}[\p{L}\p{M}]*|[^\p{L}]+")
                .Select(match => Glyph(match.Value, em, !upright && char.IsLetter(match.Value[0]))));
        }

        EquationBox Display()
        {
            var lines = new List<EquationBox>();
            foreach (var equation in Children(root))
            {
                int first = lines.Count;
                var line = new EquationBox();
                var term = new EquationBox();
                var anchors = new List<float>();
                string? mode = Property(root, "brkBin");
                var signs = Property(root, "brkBinSub");
                float continuation = int.TryParse(Property(root, "wrapIndent"), out int twips) ? twips / 15f : 0;
                bool right = On(root, "wrapRight");
                float? aligned = null;
                EquationBox? prefix = null, tail = null, head = null;
                bool manual = false;
                void Finish()
                {
                    if (line.Width > 0)
                    {
                        if (right && lines.Count > first && aligned == null && line.Width < width)
                        {
                            var shifted = new EquationBox();
                            shifted.Place(line, width - line.Width, 0);
                            line = shifted;
                        }
                        lines.Add(line);
                    }
                    aligned = null;
                    anchors.Clear();
                    line = new();
                }
                void Flush(float reserve = 0, EquationBox? suffix = null)
                {
                    if (term.Width == 0 && term.Height == 0 && prefix == null && suffix == null) return;
                    float needed = term.Width + (prefix?.Width ?? 0) + (suffix?.Width ?? 0);
                    if (line.Width > 0 && line.Width + needed + reserve > width)
                    {
                        if (tail != null) line.Place(tail, line.Width, 0);
                        Finish();
                        prefix = head ?? prefix;
                    }
                    if (line.Width == 0 && lines.Count > first)
                    {
                        needed = term.Width + (prefix?.Width ?? 0) + (suffix?.Width ?? 0);
                        line.Width = Math.Min(aligned ?? continuation, Math.Max(0, width - needed - reserve));
                    }
                    void Operator(EquationBox mark)
                    {
                        anchors.Add(line.Width);
                        line.Place(mark, line.Width, 0);
                    }
                    if (prefix != null) Operator(prefix);
                    line.Place(term, line.Width, 0);
                    if (suffix != null) Operator(suffix);
                    term = new();
                    prefix = tail = head = null;
                }
                EquationBox Binary(char symbol)
                {
                    var box = new EquationBox();
                    float gap = size * 0.22f;
                    box.Place(Glyph(symbol == '-' ? "−" : symbol.ToString(), size), gap, 0);
                    box.Width += gap;
                    return box;
                }
                void Boundary(JsonElement node, EquationBox? mark, bool forced, bool minus = false)
                {
                    var end = mark;
                    var start = mark;
                    if (mode == "repeat" && minus)
                    {
                        if (signs == "+-") end = Binary('+');
                        if (signs == "-+") start = Binary('+');
                    }
                    if (mode == "after") Flush(suffix: mark);
                    else Flush(mode == "repeat" ? end?.Width ?? 0 : 0);
                    if (forced && line.Width > 0)
                    {
                        manual = true;
                        float? target = int.TryParse(Property(node, "alnAt"), out var index) && index > 0 && index <= anchors.Count
                            ? anchors[index - 1] : null;
                        if (mode == "repeat" && end != null) line.Place(end, line.Width, 0);
                        Finish();
                        aligned = target;
                        prefix = mode == "after" ? null : start;
                    }
                    else if (mode != "after")
                    {
                        prefix = mark;
                        if (mode == "repeat") { tail = end; head = start; }
                    }
                }
                bool unary = true;
                foreach (var node in Children(equation))
                {
                    bool forced = On(node, "brk");
                    if (Kind(node) != "r")
                    {
                        if (On(node, "opEmu")) Boundary(node, Build(node, size), forced);
                        else
                        {
                            if (forced) Boundary(node, null, true);
                            term.Place(Build(node, size), term.Width, 0);
                        }
                        unary = false;
                        continue;
                    }
                    var text = Text(node);
                    if (On(node, "nor") || On(node, "lit"))
                    {
                        if (forced) Boundary(node, null, true);
                        term.Place(Run(node, text, size), term.Width, 0);
                        unary = false;
                        continue;
                    }
                    text = text.Replace('-', '−');
                    int start = 0;
                    for (int i = 0; i < text.Length; i++)
                    {
                        bool op = "+-=−±∓×÷·⋅∗≠≈≤≥<>∈∉∪∩→←↔⇒⇔⊂⊃≡∝".Contains(text[i]);
                        if (op && (!unary || !"+−-±∓".Contains(text[i])))
                        {
                            term.Place(Run(node, text[start..i], size), term.Width, 0);
                            Boundary(node, Binary(text[i]), forced && i == 0, text[i] == '−');
                            start = i + 1;
                        }
                        else if (i == 0 && forced) Boundary(node, null, true);
                        if (!char.IsWhiteSpace(text[i])) unary = op || "([{⟨,;".Contains(text[i]);
                    }
                    if (forced && text.Length == 0) Boundary(node, null, true);
                    term.Place(Run(node, text[start..], size), term.Width, 0);
                }
                Flush();
                Finish();
                if (manual && first < lines.Count)
                {
                    float widest = Math.Min(width, lines.Skip(first).Max(l => l.Width));
                    for (int i = first; i < lines.Count; i++) lines[i].Width = Math.Max(lines[i].Width, widest);
                }
            }
            var stack = new EquationBox { Width = width };
            foreach (var line in lines)
            {
                if (line.Width > width) line.Scale(width / line.Width, width / line.Width);
                var x = Property(root, "jc") switch { "left" => 0, "right" => width - line.Width, _ => (width - line.Width) / 2 };
                stack.Place(line, x, stack.Height == 0 ? 0 : stack.Below + size * 0.3f + line.Above);
            }
            return stack;
        }

        EquationBox Build(JsonElement node, float em)
        {
            var children = Children(node);
            var kind = Kind(node);
            float small = em * 0.72f, gap = em * 0.1f, rule = Math.Max(0.65f, em * 0.055f);
            string? Prop(string key) => Property(node, key);
            EquationBox Part(string key, float? font = null)
            {
                foreach (var child in children) if (Kind(child) == key) return Build(child, font ?? em);
                return new();
            }
            EquationBox Stretch(string text, float height)
            {
                var glyph = Glyph(text, em);
                if (glyph.Height < height && glyph.Height > 0) glyph.Scale(1, height / glyph.Height);
                var aligned = new EquationBox();
                aligned.Place(glyph, 0, (glyph.Above - glyph.Below) / 2 - em * 0.25f);
                return aligned;
            }
            var result = new EquationBox();
            switch (kind)
            {
                case "r": return Run(node, Text(node), em);
                case "f":
                {
                    float inner = em * (display && !On(node, "smallFrac") ? 0.9f : 0.75f);
                    var num = Part("num", inner);
                    var den = Part("den", inner);
                    if (Prop("type") == "lin") return Row([num, Glyph("/", em), den]);
                    if (Prop("type") == "skw")
                    {
                        result.Place(num, 0, -em * 0.3f);
                        result.Place(Glyph("⁄", em), result.Width, 0);
                        result.Place(den, result.Width, em * 0.2f);
                        return result;
                    }
                    result.Width = Math.Max(num.Width, den.Width) + gap * 2;
                    float axis = -em * 0.25f;
                    result.Place(num, (result.Width - num.Width) / 2, axis - gap - num.Below);
                    result.Place(den, (result.Width - den.Width) / 2, axis + gap + den.Above);
                    if (Prop("type") != "noBar") result.Rule(0, axis - rule / 2, result.Width, rule);
                    return result;
                }
                case "sSub": case "sSup": case "sSubSup": case "sPre": case "nary":
                {
                    var symbol = Prop("chr") ?? "∫";
                    var body = Part("e");
                    var main = kind == "nary" ? Glyph(symbol, em * (display ? 1.4f : 1.1f)) : body;
                    var sub = On(node, "subHide") ? new EquationBox() : Part("sub", small);
                    var sup = On(node, "supHide") ? new EquationBox() : Part("sup", small);
                    var scripts = Math.Max(sub.Width, sup.Width);
                    if (kind == "nary" && display && (Prop("limLoc") ?? ("∫∬∭∮∯∰∱∲∳⨌".Contains(symbol) ? "subSup" : "undOvr")) == "undOvr")
                    {
                        float w = Math.Max(scripts, main.Width);
                        result.Place(main, (w - main.Width) / 2, 0);
                        if (sup.Width > 0) result.Place(sup, (w - sup.Width) / 2, -main.Above - sup.Below);
                        if (sub.Width > 0) result.Place(sub, (w - sub.Width) / 2, main.Below + sub.Above);
                    }
                    else
                    {
                        bool pre = kind == "sPre";
                        result.Place(main, pre ? scripts : 0, 0);
                        if (sup.Width > 0) result.Place(sup, pre ? scripts - sup.Width : main.Width, -Math.Max(em * 0.4f, main.Above - sup.Above / 2));
                        if (sub.Width > 0) result.Place(sub, pre ? scripts - sub.Width : main.Width, Math.Max(em * 0.23f, main.Below));
                    }
                    if (kind == "nary") result.Place(body, result.Width + gap, 0);
                    return result;
                }
                case "rad":
                {
                    var body = Part("e");
                    var rootSign = Stretch("√", body.Height + 2 * gap);
                    if (!On(node, "degHide")) result.Place(Part("deg", em * 0.55f), 0, -em * 0.5f);
                    result.Place(rootSign, result.Width * 0.6f, 0);
                    result.Rule(result.Width - gap, -body.Above - gap, body.Width + gap, rule);
                    result.Place(body, result.Width, 0);
                    result.Above = Math.Max(result.Above, body.Above + gap);
                    return result;
                }
                case "d":
                {
                    var entries = children.Where(c => Kind(c) == "e").Select(c => Build(c, em)).ToList();
                    float reach = entries.Count == 0 || Prop("grow") is "0" or "false" ? 0 : entries.Max(e => e.Height);
                    result.Place(Stretch(Prop("begChr") ?? "(", reach), 0, 0);
                    for (int i = 0; i < entries.Count; i++)
                    {
                        if (i > 0) result.Place(Stretch(Prop("sepChr") ?? "|", reach), result.Width, 0);
                        result.Place(entries[i], result.Width, 0);
                    }
                    result.Place(Stretch(Prop("endChr") ?? ")", reach), result.Width, 0);
                    return result;
                }
                case "m": case "eqArr":
                {
                    EquationBox[] Cells(JsonElement entry)
                    {
                        if (kind == "m") return Children(entry).Select(c => Build(c, em)).ToArray();
                        var cells = new List<EquationBox> { new() };
                        foreach (var child in Children(entry))
                        {
                            if (child.TryGetProperty("alignmentPoint", out var point) && point.GetBoolean()) cells.Add(new());
                            if (Kind(child) != "r")
                            {
                                cells[^1].Place(Build(child, em), cells[^1].Width, 0);
                                continue;
                            }
                            var parts = Text(child).Split('&');
                            for (int i = 0; i < parts.Length; i++)
                            {
                                if (i > 0) cells.Add(new());
                                cells[^1].Place(Run(child, parts[i], em), cells[^1].Width, 0);
                            }
                        }
                        return cells.ToArray();
                    }
                    var rows = children.Select(Cells).ToArray();
                    if (rows.Length == 0) return result;
                    var widths = new float[rows.Max(r => r.Length)];
                    float singleWidth = 0;
                    foreach (var r in rows)
                    {
                        if (kind == "eqArr" && r.Length == 1) singleWidth = Math.Max(singleWidth, r[0].Width);
                        else for (int i = 0; i < r.Length; i++) widths[i] = Math.Max(widths[i], r[i].Width);
                    }
                    float alignedWidth = widths.Sum();
                    float arrayWidth = Math.Max(alignedWidth, singleWidth);
                    if (kind == "eqArr") result.Width = arrayWidth;
                    var hasGrid = node.TryGetProperty("grid", out var grid);
                    float Metric(string key, float fallback = 0) =>
                        hasGrid && grid.TryGetProperty(key, out var number) ? number.GetSingle() : fallback;
                    const float px = 96f / 72;
                    float rowGap = Metric("rowEm", 0.2f) * em + Metric("rowPt") * px;
                    float columnGap = Metric("colEm", kind == "m" ? 0.6f : 0) * em + Metric("colPt") * px;
                    float advance = Metric("advance") * px;
                    var align = hasGrid && grid.TryGetProperty("align", out var a)
                        ? a.EnumerateArray().Select(entry => entry.GetString()).ToArray() : [];
                    float y = 0, first = 0, last = 0;
                    foreach (var r in rows.Where(r => r.Length > 0))
                    {
                        y += r.Max(cell => cell.Above);
                        if (first == 0) first = y;
                        last = y;
                        float x = kind == "m" ? 0 : (arrayWidth - (r.Length == 1 ? r[0].Width : alignedWidth)) / 2;
                        for (int i = 0; i < r.Length; i++)
                        {
                            float space = widths[i] - r[i].Width;
                            float offset = kind == "m" ? align.ElementAtOrDefault(i) switch
                            {
                                "left" => 0, "right" => space, _ => space / 2,
                            } : r.Length > 1 && i % 2 == 0 ? space : 0;
                            result.Place(r[i], x + offset, y);
                            x += Math.Max(advance, widths[i] + columnGap);
                        }
                        y += r.Max(cell => cell.Below) + rowGap;
                    }
                    var centered = new EquationBox();
                    float baseline = Prop("baseJc") switch
                    {
                        "top" => first, "bot" or "bottom" => last, _ => result.Height / 2 + em * 0.25f,
                    };
                    centered.Place(result, 0, -baseline);
                    return centered;
                }
                case "acc": case "bar": case "groupChr": case "limLow": case "limUpp":
                {
                    var body = Part("e");
                    result.Place(body, 0, 0);
                    bool below = kind == "limLow" || (kind is "bar" or "groupChr" && Prop("pos") != "top");
                    string symbol = Prop("chr") ?? (kind == "groupChr" ? "⏟" : "^");
                    if (kind == "bar" || (kind == "acc" && symbol is "\u0304" or "\u0305" or "¯"))
                    {
                        result.Rule(0, below ? body.Below + gap : -body.Above - gap, body.Width, rule);
                        if (below) result.Below += gap + rule;
                        else result.Above += gap + rule;
                        return result;
                    }
                    symbol = symbol switch
                    {
                        "\u0302" => "^", "\u0303" => "~", "\u20D7" => "→", "\u0307" => "˙", "\u0308" => "¨",
                        "\u0301" => "´", "\u0300" => "`", "\u030c" => "ˇ", "\u0306" => "˘", _ => symbol,
                    };
                    var mark = kind is "limLow" or "limUpp" ? Part("lim", small) : Glyph(symbol, em);
                    if (mark.Width > 0 && (kind == "groupChr" || (kind == "acc" && "^~→←↔ˇ˘".Contains(symbol))))
                        mark.Scale(Math.Max(1, body.Width / mark.Width), 1);
                    float wide = Math.Max(body.Width, mark.Width);
                    result = new EquationBox();
                    result.Place(body, (wide - body.Width) / 2, 0);
                    float slant = kind == "acc" && body.Marks.Count == 1 && body.Marks[0].Italic ? gap : 0;
                    float baseline = below ? body.Below + mark.Above : -body.Above - mark.Below;
                    if (kind == "acc") baseline += em * 0.65f;
                    result.Place(mark, (wide - mark.Width) / 2 + slant, baseline);
                    return result;
                }
                case "borderBox":
                {
                    result.Place(Part("e"), gap, 0);
                    result.Width += gap;
                    result.Above += gap;
                    result.Below += gap;
                    if (!On(node, "hideTop")) result.Rule(0, -result.Above, result.Width, rule);
                    if (!On(node, "hideBot")) result.Rule(0, result.Below - rule, result.Width, rule);
                    if (!On(node, "hideLeft")) result.Rule(0, -result.Above, rule, result.Height);
                    if (!On(node, "hideRight")) result.Rule(result.Width - rule, -result.Above, rule, result.Height);
                    if (On(node, "strikeH")) result.Rule(0, (result.Below - result.Above - rule) / 2, result.Width, rule);
                    if (On(node, "strikeV")) result.Rule((result.Width - rule) / 2, -result.Above, rule, result.Height);
                    if (On(node, "strikeBLTR")) result.Marks.Add(new("", 0, -result.Above, result.Width, result.Height, 0, false, Diagonal: -rule));
                    if (On(node, "strikeTLBR")) result.Marks.Add(new("", 0, -result.Above, result.Width, result.Height, 0, false, Diagonal: rule));
                    return result;
                }
                case "phant":
                {
                    var body = Part("e");
                    if (Prop("show") != null && !On(node, "show")) body.Marks.Clear();
                    if (On(node, "zeroWid")) body.Width = 0;
                    if (On(node, "zeroAsc")) body.Above = 0;
                    if (On(node, "zeroDesc")) body.Below = 0;
                    return body;
                }
                case "fName": return Row(children.Select(c => Kind(c) == "r" ? Run(c, Text(c), em, true) : Build(c, em)));
                default: return Row(children.Select(c => Build(c, em)));
            }
        }
    }
}
