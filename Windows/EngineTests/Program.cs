using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Libretto.Engine;

var library = NativeLibrary.Load(Path.GetFullPath(args[0]));
NativeLibrary.SetDllImportResolver(typeof(EngineClient).Assembly,
    (name, _, _) => name == "LibrettoCore" ? library : IntPtr.Zero);

EngineResult Call(object request, byte[]? payload = null)
{
    var result = EngineClient.Invoke(JsonSerializer.SerializeToUtf8Bytes(request), payload);
    if (!result.Ok) throw new InvalidDataException($"{request}: {result.Error}");
    return result;
}

JsonElement Open(string name, byte[]? bytes = null) =>
    Call(new { cmd = "open", name }, bytes ?? File.ReadAllBytes(Path.Combine(args[1], name))).Result;

JsonElement Reopen(string name)
{
    var bytes = Call(new { cmd = "save", keep = true }).Payload;
    if (bytes is not { Length: > 0 }) throw new InvalidDataException($"Empty save for {name}");
    return Open(name, bytes);
}

void CheckText(string expected)
{
    var paragraphs = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
        .Where(block => block.GetProperty("k").GetString() == "p")
        .Select(block => string.Concat(block.GetProperty("r").EnumerateArray()
            .Select(run => run.TryGetProperty("t", out var value) ? value.GetString() : "")));
    var text = string.Join("/", paragraphs);
    if (text != expected) throw new InvalidDataException($"Expected {expected}, got {text}");
    Console.WriteLine(text);
}

Call(new { cmd = "init", locale = "en-US" });
Open("FlowRows.docx");
JsonElement TableRows() => Call(new { cmd = "render" }).Result.GetProperty("blocks")[0].GetProperty("rows");
var firstRowCell = TableRows()[0].GetProperty("c")[0].GetProperty("id").GetString();
Call(new { cmd = "table", cell = firstRowCell, op = "rowKeep" });
Reopen("FlowRows.docx");
var keptRows = TableRows();
if (!keptRows[0].GetProperty("cantSplit").GetBoolean() || keptRows[1].TryGetProperty("cantSplit", out _))
    throw new InvalidDataException("The selected row did not retain its page break setting");
Call(new { cmd = "table", cell = keptRows[0].GetProperty("c")[0].GetProperty("id").GetString(), op = "rowSplit" });
Reopen("FlowRows.docx");
if (TableRows()[0].TryGetProperty("cantSplit", out _)) throw new InvalidDataException("Row still cannot split");

Open("WideTables.docx");
Reopen("WideTables.docx");
var wideTables = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Where(b => b.GetProperty("k").GetString() == "t").ToArray();
if (wideTables[0].GetProperty("pageX").GetDouble() != -32 || wideTables[0].GetProperty("w")[0].GetDouble() != 336 ||
    wideTables[1].GetProperty("pageX").GetDouble() != -40 || wideTables[3].TryGetProperty("pageX", out _))
    throw new InvalidDataException("Wide table geometry changed after saving");
Open("ScriptSizes.docx");
Reopen("ScriptSizes.docx");
var sizeDoc = Call(new { cmd = "render" }).Result;
var sizeStyles = sizeDoc.GetProperty("blocks").EnumerateArray()
    .SelectMany(p => p.GetProperty("r").EnumerateArray())
    .Select(r => sizeDoc.GetProperty("runStyles")[r.GetProperty("s").GetInt32()]).ToArray();
if (!sizeStyles.Select(s => s.GetProperty("z").GetDouble()).SequenceEqual(new double[] { 11, 20, 11, 11, 16 }) ||
    !sizeStyles[0].GetProperty("b").GetBoolean() || sizeStyles[1].TryGetProperty("b", out _) ||
    !sizeStyles[1].GetProperty("i").GetBoolean() || !sizeStyles[4].GetProperty("b").GetBoolean())
    throw new InvalidDataException("Complex script size or emphasis changed after saving");
Open("ScriptFonts.docx");
Reopen("ScriptFonts.docx");
var scripts = Call(new { cmd = "render" }).Result;
var mixedRuns = scripts.GetProperty("blocks")[0].GetProperty("r").EnumerateArray().ToArray();
var mixedFonts = mixedRuns.Select(run => scripts.GetProperty("runStyles")[run.GetProperty("s").GetInt32()].GetProperty("f").GetString()!).ToArray();
if (mixedRuns.Length != 3 || mixedRuns.Select(run => run.GetProperty("r").GetInt32()).Distinct().Count() != 1 ||
    !mixedFonts[0].StartsWith("\"Times New Roman\"") || !mixedFonts[1].StartsWith("\"MissingArabic575\", \"Arial\"") ||
    !mixedFonts[2].StartsWith("\"MS Mincho\"") || mixedRuns[1].GetProperty("t").GetString() != "مَرْحَبًا")
    throw new InvalidDataException("Mixed-script fonts or combining marks lost after save");
Open("FontTable.docx");
Reopen("FontTable.docx");
var fontDoc = Call(new { cmd = "render" }).Result;
var stacks = fontDoc.GetProperty("blocks").EnumerateArray()
    .Select(p => fontDoc.GetProperty("runStyles")[p.GetProperty("r")[0].GetProperty("s").GetInt32()].GetProperty("f").GetString()!)
    .ToArray();
if (!stacks[0].StartsWith("\"MissingBook575\", \"Times New Roman\"") || !stacks[1].EndsWith("monospace") || !stacks[2].EndsWith("serif"))
    throw new InvalidDataException("Document font substitutions changed after save");
Open("ContextSpacing.docx");
Reopen("ContextSpacing.docx");
var spaced = Call(new { cmd = "render" }).Result.GetProperty("blocks");
if (spaced[3].GetProperty("s").GetProperty("sa").GetDouble() != 18 ||
    spaced[4].GetProperty("s").GetProperty("sb").GetDouble() != 0 ||
    spaced[4].GetProperty("s").GetProperty("sa").GetDouble() != 18)
    throw new InvalidDataException("Adjacent Word paragraph spacing changed after save");
Open("ArcSector.docx");
Reopen("ArcSector.docx");
var sector = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0]
    .GetProperty("shape").GetProperty("outline").GetProperty("e");
var curves = sector.EnumerateArray().Where(e => e[0].GetString() == "C").ToArray();
if (curves.Length == 0 || Math.Abs(curves[^1][1].GetDouble() - 0.5) > 1e-8 || Math.Abs(curves[^1][2].GetDouble()) > 1e-8)
    throw new InvalidDataException("Elliptical sector lost its arc");
Console.WriteLine("Retained the Word sector and its endpoint");
Open("MixedGroup.docx");
Reopen("MixedGroup.docx");
var members = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0]
    .GetProperty("group").GetProperty("shapes");
var logo = members[0].GetProperty("media").GetProperty("id").GetString();
var graph = members[1].GetProperty("media").GetProperty("chart");
if (Call(new { cmd = "media", id = logo }).Payload is not { Length: > 0 } ||
    members[1].GetProperty("frame")[0].GetDouble() != 100 || graph.GetProperty("xTicks")[0].GetDouble() != 8)
    throw new InvalidDataException("Grouped picture or chart changed on reopen");
Console.WriteLine("Grouped media retained its bytes, frame and chart scale");

JsonElement[] Embedded(JsonElement info) => info.GetProperty("forms").EnumerateArray()
    .Where(f => f.GetProperty("id").GetString()!.StartsWith("embedded/", StringComparison.Ordinal)).ToArray();
var office = Embedded(Open("EmbeddedOffice.docx"));
var answers = new[] { " Zoë & 小林 ", "Solo", "Cell", "-3.75", "Bonjour" };
foreach (var i in new[] { 0, 1, 3, 4 })
    Call(new { cmd = "fillForm", id = office[i].GetProperty("id").GetString(), value = answers[i] });
Call(new { cmd = "undo" });
Call(new { cmd = "redo" });
if (!Embedded(Reopen("EmbeddedOffice.docx")).Select(f => f.GetProperty("value").GetString()).SequenceEqual(answers))
    throw new InvalidDataException("Embedded Office edits changed on reopen");

Open("RichSmartArt.docx");
Reopen("RichSmartArt.docx");
var richNode = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("group").GetProperty("shapes")[1];
var richLines = richNode.GetProperty("paras");
if (richNode.GetProperty("text").GetString() != "Step 1\nPlan\nDraft" || !richLines[0].GetProperty("runs")[0].GetProperty("b").GetBoolean() ||
    richLines[0].GetProperty("runs")[1].GetProperty("c").GetString() != "FFDC72" || richLines[1].GetProperty("runs")[0].GetProperty("z").GetDouble() != 9.5)
    throw new InvalidDataException("Lost SmartArt label styles or breaks");

Open("SmartGroups.docx");
Reopen("SmartGroups.docx");
var smartCanvas = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("group");
var smartMembers = smartCanvas.GetProperty("shapes");
if (smartCanvas.GetProperty("w").GetDouble() != 300 || smartCanvas.GetProperty("h").GetDouble() != 200 ||
    !smartMembers[0].GetProperty("fh").GetBoolean() || smartMembers[1].GetProperty("frame")[0].GetDouble() != 200 ||
    smartMembers[2].GetProperty("frame")[0].GetDouble() != 20 || smartMembers[1].GetProperty("fs").GetDouble() != 14)
    throw new InvalidDataException("Lost mirrored SmartArt group placement");

Open("Connectors.docx");
Reopen("Connectors.docx");
var routes = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("diagram");
if (routes[0].GetProperty("outline").GetProperty("e")[1][1].GetDouble() != 0.25 ||
    routes[1].GetProperty("outline").GetProperty("e")[1][0].GetString() != "Q" ||
    routes[2].GetProperty("directions")[3].GetDouble() != 1)
    throw new InvalidDataException("SmartArt lost routed connectors");

Open("SmartHierarchy.docx");
Reopen("SmartHierarchy.docx");
var hierarchy = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("diagram");
var nodes = hierarchy.EnumerateArray().Where(s => s.GetProperty("text").GetString() != "").ToArray();
if (!nodes.Select(s => s.GetProperty("text").GetString()).SequenceEqual(new[] { "Orchestra", "Brass", "Strings" }) ||
    hierarchy.GetArrayLength() != 7 || nodes[0].GetProperty("frame")[1].GetDouble() >= nodes[1].GetProperty("frame")[1].GetDouble())
    throw new InvalidDataException("SmartArt parent, sibling order or connectors changed on reopen");

foreach (var (file, expected) in new[] {
    ("ChartLabels.docx", new[] { "A / 40%", "B / 25%", "C / 20%", "Other" }),
    ("ValueLabels.docx", new[] { "R1=10.00", "R1=-5.00", "R1=20.00", "R1=15.00", "R1=8.00" })
})
{
    Open(file);
    Reopen(file);
    var renderedChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
    if (file == "ValueLabels.docx" && renderedChart.GetProperty("yTickLabels")[0].GetString() != "($5.00)")
        throw new InvalidDataException("Negative currency tick lost its format");
    var dataLabels = renderedChart.GetProperty("labels");
    if (!dataLabels.EnumerateArray().Select(item => item[0].GetString()).SequenceEqual(expected))
        throw new InvalidDataException($"Chart labels changed on reopen for {file}");
}

Open("Gradients.docx");
Reopen("Gradients.docx");
var gradientSeries = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("series")[0];
if (gradientSeries.GetProperty("grad").GetProperty("lin")[0].GetDouble() != 90 ||
    gradientSeries.GetProperty("pg").GetProperty("1").GetProperty("stops")[1][2].GetDouble() != 0.8 ||
    gradientSeries.GetProperty("pc").GetProperty("3").GetString() != "923583")
    throw new InvalidDataException("Chart series gradient or point override lost on reopen");

foreach (var (splitName, part, sum) in new[] { ("PieOfPie.docx", 3, "12%"), ("BarOfPie.docx", 1, "23%") })
{
    Open(splitName);
    Reopen(splitName);
    var splitChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
    var slices = splitChart.GetProperty("pieFaces");
    if (slices.GetArrayLength() != 6 || slices[4][1].GetInt32() != part ||
        splitChart.GetProperty("pieSplit").GetProperty("lines").GetArrayLength() != 2 ||
        splitChart.GetProperty("labels")[5][0].GetString() != sum)
        throw new InvalidDataException($"Lost secondary plot in {splitName}");
}

Open("BoxColumns.docx");
Reopen("BoxColumns.docx");
var linkedRuns = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r");
var firstBox = linkedRuns[0].GetProperty("shape");
var priorColumns = linkedRuns[1].GetProperty("shape").GetProperty("previousBoxes");
if (firstBox.GetProperty("textColumns").GetInt32() != 2 || !firstBox.GetProperty("rtlColumns").GetBoolean() ||
    priorColumns.GetArrayLength() != 2 || Math.Abs(priorColumns[0][0].GetDouble() - 92) > 0.01)
    throw new InvalidDataException("Lost linked column flow");

foreach (var name in new[] { "ReversedBars.docx", "OnTicks.docx" })
{
    Open(name);
    Reopen(name);
    var data = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
    var firstSeries = data.GetProperty("series")[0];
    var start = name == "OnTicks.docx" ? 1 : 0.9375;
    if (!data.GetProperty("reversedCategories").GetBoolean() || data.GetProperty("labels")[0][1].GetDouble() != start ||
        firstSeries.GetProperty("segments")[0][0].GetDouble() != start)
        throw new InvalidDataException("Reversed categories separated annotations from values");
}

foreach (var name in new[] { "AxisTitles.docx", "AxisUnits.docx" })
{
    Open(name);
    Reopen(name);
    var graphData = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
    var titles = graphData.GetProperty("axisTitles");
    if (name == "AxisTitles.docx" ? titles.GetArrayLength() != 3 || graphData.TryGetProperty("title", out _) :
        graphData.GetProperty("title").GetString() != "Road test" || titles[0].GetProperty("text").GetString() != "Time (s)")
        throw new InvalidDataException("Chart or axis title changed during save");
}

Open("PictureMarkers.docx");
Reopen("PictureMarkers.docx");
var pictureSeries = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("series")[0];
var pointMarkers = pictureSeries.GetProperty("symbols");
var seriesIcon = pictureSeries.GetProperty("symbol").GetProperty("picture").GetString();
var pointIcon = pointMarkers.GetProperty("1").GetProperty("picture").GetString();
if (pointMarkers.GetProperty("2").TryGetProperty("picture", out _) || pointMarkers.GetProperty("3").TryGetProperty("picture", out _) ||
    Call(new { cmd = "media", id = seriesIcon }).Payload is not [137, 80, 78, 71, ..] ||
    Call(new { cmd = "media", id = pointIcon }).Payload is not [137, 80, 78, 71, ..] || pointIcon == seriesIcon)
    throw new InvalidDataException("Chart-local marker images did not survive save");
Console.WriteLine("Resolved embedded chart pictures and excluded external and missing markers");

foreach (var name in new[] { "SmoothXY.docx", "SmoothGaps.docx" })
{
    Open(name);
    Reopen(name);
    var data = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("series")[0];
    var path = data.GetProperty("linePath");
    if (name == "SmoothXY.docx" ? path.GetArrayLength() != 6 || path[1][3].GetDouble() != path[1][5].GetDouble()
        : path.GetArrayLength() != 5 || path[2].GetArrayLength() != 2 || data.GetProperty("missing")[0].GetInt32() != 2)
        throw new InvalidDataException("Lost curve or connected across a gap");
}

foreach (var name in new[] { "Symbols.docx", "PointStyles.docx" })
{
    Open(name);
    Reopen(name);
    var data = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("series")[0];
    var styles = data.GetProperty("symbols");
    if (data.GetProperty("symbol").GetProperty("name").GetString() != "diamond" ||
        styles.GetProperty("2").GetProperty("name").GetString() != "none" ||
        styles.GetProperty("3").GetProperty("outline").GetString() != "007455" ||
        (name == "Symbols.docx" && data.GetProperty("segments").GetArrayLength() != 5))
        throw new InvalidDataException("Lost marker styles or scatter connections");
}

Open("Intervals.docx");
Reopen("Intervals.docx");
var intervalChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
if (intervalChart.GetProperty("yTicks").GetArrayLength() != 7 || intervalChart.GetProperty("secondaryTicks").GetArrayLength() != 4 ||
    Math.Abs(intervalChart.GetProperty("secondaryTickPositions")[0].GetDouble() - 0.1) > 1e-9)
    throw new InvalidDataException("Secondary axis did not retain its own major interval");
Open("LogIntervals.docx");
Reopen("LogIntervals.docx");
var logChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
if (logChart.GetProperty("xTickPositions")[0].GetDouble() != 0.25 || logChart.GetProperty("yTicks")[1].GetDouble() != 10)
    throw new InvalidDataException("Lost reversed and logarithmic tick positions");

Open("Heading.docx");
Reopen("Heading.docx");
var chartHeading = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("heading");
var headingRuns = chartHeading.GetProperty("lines")[0].GetProperty("runs");
if (headingRuns[0][5].GetString() != "Georgia" || !chartHeading.GetProperty("lines")[1].GetProperty("runs")[0][4].GetBoolean() ||
    headingRuns[1][0].GetString() != "sales" || headingRuns[1][2].GetString() != "1C7048" || !headingRuns[1][4].GetBoolean() ||
    Math.Abs(chartHeading.GetProperty("inset").GetDouble() - 45) > 0.001)
    throw new InvalidDataException("Lost Word chart title style or position");

Open("Legend.docx");
Reopen("Legend.docx");
var legendChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
var legendLayout = legendChart.GetProperty("legendLayout");
var keys = legendLayout.GetProperty("entries");
if (keys[0][4].GetDouble() != 10 || !keys[0][6].GetBoolean() || keys[1][5].GetString() != "992244" ||
    keys[1][6].GetBoolean() || !keys[1][7].GetBoolean() || keys[1][8].GetString() != "Georgia")
    throw new InvalidDataException("Lost Word legend typography");
if (legendChart.GetProperty("legend").GetString() != "tr" || legendChart.GetProperty("series").GetArrayLength() != 3 ||
    legendLayout.GetProperty("entries").GetArrayLength() != 2 || legendLayout.GetProperty("entries")[1][0].GetInt32() != 2 ||
    legendLayout.GetProperty("inset").GetDouble() != 0 || Math.Abs(legendLayout.GetProperty("frame")[0].GetDouble() - 207) > 0.001)
    throw new InvalidDataException("Lost Word legend placement or hidden entries");

Open("PieLeaders.docx");
Reopen("PieLeaders.docx");
var externalPie = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
var movedLabel = externalPie.GetProperty("labels")[1];
if (!externalPie.GetProperty("outsideLabels").GetBoolean() || Math.Abs(movedLabel[5].GetDouble() - 246) > 0.001 ||
    !movedLabel[7].GetBoolean() || movedLabel[11].GetString() != "35618D" || movedLabel[12].GetDouble() != 1.25)
    throw new InvalidDataException("Lost pie label placement or leader style");

Open("Pie3D.docx");
Reopen("Pie3D.docx");
var pie = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
var pieFaces = pie.GetProperty("pieFaces").EnumerateArray().ToArray();
if (pieFaces.Count(face => face[2].GetDouble() == 0) != 5 || !pieFaces.Any(face => face[2].GetDouble() > 0) ||
    pie.GetProperty("labels")[1][0].GetString() != "30%" || pie.GetProperty("labels")[1][2].GetDouble() <= 0.6)
    throw new InvalidDataException("Lost the projected pie or exploded slice label on reopen");

Open("Surface.docx");
Reopen("Surface.docx");
var surface = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("surface");
if (surface.GetProperty("colors")[3].GetString() != "FFAD48" || surface.GetProperty("labels").GetArrayLength() != 10 ||
    surface.GetProperty("marks").EnumerateArray().Select(mark => mark[0].GetInt32()).Distinct().Count() != 4)
    throw new InvalidDataException("Surface chart bands or axis labels changed on reopen");

Open("Stock.docx");
Reopen("Stock.docx");
var candles = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart").GetProperty("candles");
if (candles.GetArrayLength() != 3 || candles[0].GetProperty("open").GetDouble() != 0.25 ||
    candles[1].GetProperty("fill").GetString() != "CC3344" || candles[2].GetProperty("close").GetDouble() != 0.5)
    throw new InvalidDataException("Stock prices or colors changed on reopen");

Open("SolidCharts.docx");
Reopen("SolidCharts.docx");
var solids = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray().Skip(1)
    .Select(b => b.GetProperty("r")[0].GetProperty("chart").GetProperty("surface").GetProperty("marks")
        .EnumerateArray().Select(m => m.GetArrayLength()).ToArray()).ToArray();
if (solids.Length != 4 || solids[0].Count(n => n > 9) != 4 || !solids[0].Contains(7) ||
    solids[1].Count(n => n > 9) != 3 || !solids[2].Contains(7) || solids[3].Any(n => n > 9))
    throw new InvalidDataException("Projected round caps or pointed faces changed on reopen");

Open("DepthCharts.docx");
Reopen("DepthCharts.docx");
var projectedCharts = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray().Skip(1)
    .Select(b => b.GetProperty("r")[0].GetProperty("chart")).ToArray();
if (!projectedCharts.Select(c => c.GetProperty("kind").GetString()).SequenceEqual(new[] { "column", "bar", "line", "area" }) ||
    !projectedCharts.Select(c => c.GetProperty("surface").GetProperty("marks").EnumerateArray().Count(m => m.GetArrayLength() > 5))
        .SequenceEqual(new[] { 48, 48, 6, 36 }))
    throw new InvalidDataException("The projected chart faces changed on reopen");

Open("ChartStacks.docx");
Reopen("ChartStacks.docx");
var stackChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
var bands = stackChart.GetProperty("series")[1].GetProperty("spans");
if (!stackChart.GetProperty("percentAxis").GetBoolean() || bands[0][0].GetDouble() != 0.25 ||
    bands[1][0].GetDouble() != 0.75 || bands[2][1].GetDouble() != 0 ||
    stackChart.GetProperty("series")[3].GetProperty("spans")[1][1].GetDouble() != 0.5)
    throw new InvalidDataException("Stacked chart percentages or secondary lines changed on reopen");

Open("ChartTrends.docx");
Reopen("ChartTrends.docx");
var trendChart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("r")[0].GetProperty("chart");
var lines = trendChart.GetProperty("series")[0].GetProperty("segments");
if (lines[1][1].GetDouble() != 0.2 || lines[1][3].GetDouble() != 0.5 ||
    !lines.EnumerateArray().Skip(3).Any(line => Math.Abs(line[0].GetDouble() - 0.5) < 1e-8 && Math.Abs(line[1].GetDouble() - 0.4) < 1e-8))
    throw new InvalidDataException("Column chart trend or custom error bars changed on reopen");

Open("MathAlphabets.docx");
var mathLetters = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Select(block => Libretto.Pages.EquationBox.Layout(block.GetProperty("r")[0].GetProperty("math"), 16, 500, 500,
        (text, size, italic) => (text.Length * 8, 12, 4))).ToArray();
if (!mathLetters.Select(b => string.Concat(b.Marks.Select(m => m.Text))).SequenceEqual(new[] {
    "ℂℍℕℙℚℝℤ𝕩𝟚", "ℬℰℱℋℒℐℳℛℯℊℴ", "ℭℌℑℜℨ𝔞𝔟𝔠", "𝘼𝙭𝟭𝞫", "𝚃𝚡𝟶𝟷", "𝐙𝛂𝛀𝟗", "𝒙𝝏𝜽", "a+b" }))
    throw new InvalidDataException("Wrong Office Math alphabet");

foreach (var (fileName, endSign, startSign, inset) in new[] {
    ("BreakAfter.docx", "−", "", 152), ("BreakRepeat.docx", "+", "−", 32), ("BreakMinus.docx", "−", "+", 16)
})
{
    Open(fileName);
    Reopen(fileName);
    var loaded = Call(new { cmd = "render" }).Result.GetProperty("blocks");
    Libretto.Pages.EquationBox LayoutAt(int index) => Libretto.Pages.EquationBox.Layout(
        loaded[index].GetProperty("r")[0].GetProperty("math"), 16, 160, 1000, (text, size, italic) => (text.Length * 8, 12, 4));
    var splitBox = LayoutAt(1);
    var rowsOfMath = splitBox.Marks.GroupBy(m => m.Y).ToArray();
    if (rowsOfMath.Length != 2 || string.Concat(rowsOfMath[0].Select(m => m.Text)) != "a=b" + endSign ||
        string.Concat(rowsOfMath[1].Select(m => m.Text)) != startSign + "c" || Math.Abs(rowsOfMath[1].First().X - inset - (startSign == "" ? 0 : 3.52)) > 0.001)
        throw new InvalidDataException("Wrong manual operator break in " + fileName);
    if (string.Concat(LayoutAt(3).Marks.Select(m => m.Text)) != "v=−a−b+c")
        throw new InvalidDataException("Unary sign or unbroken subtraction changed");
    var wrappedRows = LayoutAt(4).Marks.GroupBy(m => m.Y).ToArray();
    if (wrappedRows.Length < 3 || wrappedRows.SkipLast(1).Any(row => row.Last().Text != endSign) ||
        wrappedRows.Skip(1).Any(row => row.First().Text != (startSign == "" ? "def" : startSign)) ||
        wrappedRows.Any(row => row.Last().X + row.Last().Width > 160))
        throw new InvalidDataException("Wrong automatic operator break in " + fileName);
}

foreach (var mathFile in new[] { "MathDefaults.docx", "MathParagraph.docx" })
{
    Open(mathFile);
    Reopen(mathFile);
    var mathBlocks = Call(new { cmd = "render" }).Result.GetProperty("blocks");
    var displayMath = mathBlocks[1].GetProperty("r")[0].GetProperty("math");
    var parts = displayMath.GetProperty("c")[0].GetProperty("c");
    var defaultBox = Libretto.Pages.EquationBox.Layout(displayMath, 16, 500, 500, (text, size, italic) => (text.Length * size / 2, size, size / 4));
    if (parts[0].GetProperty("p").GetProperty("limLoc").GetString() != "subSup" ||
        parts[2].GetProperty("p").GetProperty("limLoc").GetString() != "undOvr" ||
        !defaultBox.Marks.Any(m => m.Text.StartsWith("a") && m.Size == 12) ||
        (defaultBox.Marks.Min(m => m.X) > 250) != (mathFile == "MathDefaults.docx"))
        throw new InvalidDataException("Equation defaults did not survive reopening");
}

Open("EquationBorders.docx");
var equationBoxes = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Select(block => Libretto.Pages.EquationBox.Layout(block.GetProperty("r")[0].GetProperty("math"), 16, 500, 500,
        (text, size, italic) => (text.Length * 8, 12, 4))).ToArray();
if (!equationBoxes.Select(b => b.Marks.Count(m => m.Text.Length == 0)).SequenceEqual(new[] { 4, 2, 1, 1, 1, 1, 6 }) ||
    equationBoxes[4].Marks.Last().Diagonal >= 0 || equationBoxes[5].Marks.Last().Diagonal <= 0 ||
    equationBoxes[2].Marks.Last().Width != equationBoxes[2].Width || equationBoxes[3].Marks.Last().Height != equationBoxes[3].Height)
    throw new InvalidDataException("Wrong equation border or strike direction");

Open("EquationArray.docx");
var arrayMath = Call(new { cmd = "render" }).Result.GetProperty("blocks")[0].GetProperty("r")[0].GetProperty("math");
var arrayBox = Libretto.Pages.EquationBox.Layout(arrayMath, 16, 500, 500, (text, size, italic) => (text.Length * 8, 12, 4));
var operators = arrayBox.Marks.Where(mark => mark.Text.StartsWith("=")).Select(mark => mark.X);
if (arrayBox.Width != 96 || !operators.SequenceEqual(new[] { 44f, 44f, 44f }) ||
    arrayBox.Marks.Single(mark => mark.Text == "9").X != 44 || arrayBox.Marks.Single(mark => mark.Text == "77").X != 40)
    throw new InvalidDataException("Equation array lost alignment or counted an unmarked line as a column");

Open("KeptRows.docx");
for (int pass = 0; pass < 2; pass++)
{
    var keptTable = Call(new { cmd = "render" }).Result.GetProperty("blocks")[20].GetProperty("rows");
    if (keptTable[0].GetProperty("keepGroup").GetInt32() != 4 || keptTable[13].GetProperty("keepGroup").GetInt32() != 3 ||
        keptTable[0].TryGetProperty("keepRows", out _) || keptTable[16].TryGetProperty("keepGroup", out _))
        throw new InvalidDataException("Expected header and paragraph row groups independent of vertical merges");
    if (pass == 0) Reopen("KeptRows.docx");
}

Open("SavedPagination.docx");
var savedStart = Call(new { cmd = "render" }).Result.GetProperty("blocks")[23];
if (savedStart.GetProperty("renderedPage").GetInt32() != 1 || savedStart.TryGetProperty("pb", out _))
    throw new InvalidDataException("Saved pagination became a manual break");

Open("Matrix.docx");
var equation = Call(new { cmd = "render" }).Result.GetProperty("blocks")[0].GetProperty("r")[0].GetProperty("math");
var matrix = Libretto.Pages.EquationBox.Layout(equation, 16, 500, 500, (text, size, italic) => (text.Length * 8, 12, 4));
if (matrix.Above != 12 || matrix.Height != 48 || matrix.Width != 104 ||
    matrix.Marks.First(m => m.Text == "3").X != 16 || matrix.Marks.First(m => m.Text == "2").X != 80)
    throw new InvalidDataException("Matrix column alignment, baseline or spacing changed");
Console.WriteLine("Matrix aligned to the first row with a 60-point column advance");

foreach (bool accept in new[] { true, false })
{
    const string file = "MultiMove.docx";
    var id = Open(file).GetProperty("structure")[0].GetProperty("id").GetString();
    Call(new { cmd = "structure", id, accept });
    Reopen(file);
    CheckText(accept ? "AB/CX/YD" : "AX/YB/CD");
}

void Fill(string file, string value, string expected)
{
    var id = Open(file).GetProperty("forms")[0].GetProperty("id").GetString();
    Call(new { cmd = "fillForm", id, value });
    Call(new { cmd = "undo" });
    Call(new { cmd = "redo" });
    var saved = Reopen(file).GetProperty("forms")[0].GetProperty("value").GetString();
    if (saved != value) throw new InvalidDataException($"{file} reopened with {saved}");
    CheckText(expected);
}

const string boundFile = "MappedControls.docx";
var boundFields = Open(boundFile).GetProperty("forms");
const string boundPhoto = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC";
Call(new { cmd = "fillForm", id = boundFields[1].GetProperty("id").GetString(), value = boundPhoto });
boundFields = Reopen(boundFile).GetProperty("forms");
var boundBlocks = Call(new { cmd = "render" }).Result.GetProperty("blocks");
var photoId = boundBlocks[0].GetProperty("r")[0].GetProperty("id").GetString();
if (photoId == "rId2" || photoId != boundBlocks[1].GetProperty("picture").GetProperty("id").GetString()
    || boundBlocks[2].GetProperty("r")[0].GetProperty("id").GetString() != "rId2"
    || Convert.ToBase64String(Call(new { cmd = "media", id = photoId }).Payload!) != boundPhoto)
    throw new InvalidDataException("Mapped pictures did not retain the replacement");
Call(new { cmd = "fillForm", id = boundFields[6].GetProperty("id").GetString(), value = "Bleu" });
boundFields = Reopen(boundFile).GetProperty("forms");
if (boundFields[4].GetProperty("value").GetString() != "B" || boundFields[5].GetProperty("value").GetString() != "Blue")
    throw new InvalidDataException("Mapped choices diverged");

const string rowsFile = "MappedRows.docx";
var rowFields = Open(rowsFile).GetProperty("forms");
if (rowFields[0].GetProperty("locked").GetBoolean()) throw new InvalidDataException("Expected editable mapped row count");
Call(new { cmd = "fillForm", id = rowFields[2].GetProperty("id").GetString(), value = "Mia" });
var savedRows = Reopen(rowsFile).GetProperty("forms");
if (savedRows[1].GetProperty("value").GetString() != "Ada" || savedRows[2].GetProperty("value").GetString() != "Mia")
    throw new InvalidDataException("Mapped rows did not retain distinct values");
void ResizeMappedRows(string count)
{
    Call(new { cmd = "fillForm", id = savedRows[0].GetProperty("id").GetString(), value = count });
    savedRows = Reopen(rowsFile).GetProperty("forms");
    if (savedRows[0].GetProperty("value").GetString() != count) throw new InvalidDataException("Mapped count lost");
}
ResizeMappedRows("3");
if (savedRows[3].GetProperty("value").GetString() != "" || savedRows[3].GetProperty("locked").GetBoolean())
    throw new InvalidDataException("New mapped row must be blank and editable");
Call(new { cmd = "fillForm", id = savedRows[3].GetProperty("id").GetString(), value = "Lin" });
savedRows = Reopen(rowsFile).GetProperty("forms");
if (savedRows[3].GetProperty("value").GetString() != "Lin" || savedRows[2].GetProperty("value").GetString() != "Mia")
    throw new InvalidDataException("New row overwrote an existing row");
ResizeMappedRows("1");

Fill("MappedName.docx", "Zoë & 小林", "By Zoë & 小林!");
Fill("NestedInline.docx", "Zoë 🎼", "By Zoë 🎼!");
Fill("LegacyDate.docx", "2024-02-29", "29/02/2024");

Open("TableRegions.pages");
foreach (var (operation, row) in new[] { ("rowAbove", 0), ("columnBefore", 0), ("rowBelow", 4) })
{
    var target = NativeRows()[row].GetProperty("c")[0].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = operation });
}
var regionSave = Call(new { cmd = "save", keep = true });
if (regionSave.Result.GetProperty("format").GetString() != "pages")
    throw new InvalidDataException("Converted a Pages table with header columns or footers");
Open("TableRegions.pages", regionSave.Payload);
var regionRows = NativeRows();
if (regionRows.GetArrayLength() != 6 || !regionRows[1].GetProperty("hd").GetBoolean() ||
    regionRows[4].GetProperty("c")[4].GetProperty("b")[0].GetProperty("r")[0].GetProperty("t").GetString() != "B2")
    throw new InvalidDataException("Changed a Pages header or footer during insertion");

Open("TableBoundary.pages");
foreach (var (operation, rowIndex, expectedRows) in new[] { ("rowBelow", 254, 257), ("deleteRow", 255, 256) })
{
    var target = NativeRows()[rowIndex].GetProperty("c")[0].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = operation });
    var boundarySave = Call(new { cmd = "save", keep = true });
    if (boundarySave.Result.GetProperty("format").GetString() != "pages")
        throw new InvalidDataException($"Unexpected conversion at row 256 after {operation}");
    Open("TableBoundary.pages", boundarySave.Payload);
    var boundaryRows = NativeRows();
    if (boundaryRows.GetArrayLength() != expectedRows ||
        boundaryRows[expectedRows - 1].GetProperty("c")[1].GetProperty("b")[0].GetProperty("r")[0].GetProperty("t").GetString() != "B2")
        throw new InvalidDataException("A Pages cell disappeared across the tile boundary");
}

Open("Sample.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Sample.pages"));
JsonElement NativeRows() => Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .First(block => block.TryGetProperty("rows", out _)).GetProperty("rows");
foreach (var operation in new[] { "rowBelow", "columnAfter" })
{
    var target = NativeRows()[0].GetProperty("c")[0].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = operation });
    var gridSave = Call(new { cmd = "save", keep = true });
    if (gridSave.Result.GetProperty("format").GetString() != "pages")
        throw new InvalidDataException($"Unexpected conversion after {operation}");
    Open("Sample.pages", gridSave.Payload);
}
if (NativeRows().GetArrayLength() != 3 || NativeRows()[2].GetProperty("c")[2].GetProperty("b")[0].GetProperty("r")[0].GetProperty("t").GetString() != "B2")
    throw new InvalidDataException("Shifted Pages cell lost its value");

foreach (var operation in new[] { "deleteRow", "deleteColumn" })
{
    var target = NativeRows()[0].GetProperty("c")[0].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = operation });
    var shrunk = Call(new { cmd = "save", keep = true });
    if (shrunk.Result.GetProperty("format").GetString() != "pages")
        throw new InvalidDataException($"Unexpected conversion after {operation}");
    Open("Sample.pages", shrunk.Payload);
}
if (NativeRows().GetArrayLength() != 2 || NativeRows()[1].GetProperty("c")[1].GetProperty("b")[0].GetProperty("r")[0].GetProperty("t").GetString() != "B2")
    throw new InvalidDataException("Deleted the wrong Pages cell");

foreach (var enabled in new[] { true, false })
{
    var target = NativeRows()[0].GetProperty("c")[0].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = "headerRow" });
    var headerSave = Call(new { cmd = "save", keep = true });
    if (headerSave.Result.GetProperty("format").GetString() != "pages")
        throw new InvalidDataException("Unexpected conversion after header change");
    Open("Sample.pages", headerSave.Payload);
    if (NativeRows()[0].TryGetProperty("hd", out _) != enabled)
        throw new InvalidDataException("Lost the Pages header row setting");
    Open("TableHeaders.docx", Call(new { cmd = "save", keep = true, format = "docx" }).Payload);
    if (NativeRows()[0].TryGetProperty("hd", out _) != enabled)
        throw new InvalidDataException("Lost the header row on Word export");
    Open("Sample.pages", headerSave.Payload);
}

Open("Sample.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Sample.pages"));
foreach (var operation in new[] { "mergeCells", "splitCell" })
{
    var cells = NativeRows();
    var mergeStart = cells[0].GetProperty("c")[0].GetProperty("id").GetString();
    var last = cells[1].GetProperty("c").EnumerateArray().Last().GetProperty("id").GetString();
    Call(new { cmd = "table", cell = mergeStart, endCell = last, op = operation });
    var savedGrid = Call(new { cmd = "save", keep = true });
    if (savedGrid.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException(operation);
    Open("Sample.pages", savedGrid.Payload);
    var top = NativeRows()[0].GetProperty("c")[0];
    if (top.GetProperty("b").GetArrayLength() != 4 || top.TryGetProperty("rowSpan", out _) != (operation == "mergeCells"))
        throw new InvalidDataException("Merged text or span changed on save");
}

Open("Mixed.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Mixed.pages"));
var mixedCharts = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Where(block => block.TryGetProperty("r", out _)).SelectMany(block => block.GetProperty("r").EnumerateArray())
    .Where(run => run.TryGetProperty("chart", out _)).Select(run => run.GetProperty("chart"))
    .ToDictionary(chart => chart.GetProperty("title").GetString()!);
if (mixedCharts["Sales & Rate"].GetProperty("secondaryTicks")[4].GetDouble() != 1000 ||
    mixedCharts["Mixed"].GetProperty("series")[1].GetProperty("k").GetString() != "area" ||
    mixedCharts["Donut"].GetProperty("kind").GetString() != "doughnut" ||
    mixedCharts["Donut"].GetProperty("radii").GetArrayLength() != 4 ||
    mixedCharts["Radar"].GetProperty("kind").GetString() != "radar")
    throw new InvalidDataException("Lost Pages chart types or secondary scale");

Open("Plot.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Plot.pages"));
var plots = Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Where(block => block.TryGetProperty("r", out _)).SelectMany(block => block.GetProperty("r").EnumerateArray())
    .Where(run => run.TryGetProperty("chart", out _)).Select(run => run.GetProperty("chart"))
    .ToDictionary(chart => chart.GetProperty("kind").GetString()!, chart => chart.GetProperty("series"));
if (plots["scatter"][0].GetProperty("markers")[1][0].GetInt32() != 2 ||
    plots["bubble"][1].GetProperty("markers")[0][1].GetDouble() != 0 ||
    plots["bubble"][0].GetProperty("markers")[1][3].GetDouble() != Math.Sqrt(0.4))
    throw new InvalidDataException("Lost Pages scatter points or bubble sizes");

JsonElement FirstPicture() => Call(new { cmd = "render" }).Result.GetProperty("blocks").EnumerateArray()
    .Where(b => b.TryGetProperty("r", out _)).SelectMany(b => b.GetProperty("r").EnumerateArray())
    .First(r => r.TryGetProperty("id", out var imageId) && imageId.GetString()!.StartsWith("rId"));
const string picturePage = "Adjusted.pages";
var adjustedPath = "Apple/LibrettoTests/Resources/" + picturePage;
Open(picturePage, File.ReadAllBytes(adjustedPath));
using (var source = System.IO.Compression.ZipFile.OpenRead(adjustedPath))
using (var rendition = source.GetEntry("Data/Version-115.png")!.Open())
using (var expected = new MemoryStream())
{
    rendition.CopyTo(expected);
    var visible = Call(new { cmd = "media", id = FirstPicture().GetProperty("id").GetString() }).Payload;
    if (!visible.SequenceEqual(expected.ToArray())) throw new InvalidDataException("Ignored the adjusted Pages image");
}
JsonElement PictureField(string key) => Call(new { cmd = "info" }).Result.GetProperty("forms").EnumerateArray()
    .First(f => f.GetProperty("id").GetString()!.StartsWith("picture/") && f.GetProperty("id").GetString()!.EndsWith("/" + key));
void EditPicture(string key, string value) => Call(new { cmd = "fillForm", id = PictureField(key).GetProperty("id").GetString(), value });
const string replacementPicture = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC";
EditPicture("replace", replacementPicture);
EditPicture("link", "https://example.org/blue");
EditPicture("alt", "Blue 💧");
EditPicture("rotation", "30");
var pictureSave = Call(new { cmd = "save", keep = true });
if (pictureSave.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Lost Pages image format");
Open(picturePage, pictureSave.Payload);
var replacedImage = FirstPicture();
if (!replacedImage.GetProperty("crop").EnumerateArray().Select(x => x.GetDouble()).SequenceEqual(new[] { .125, .25, .125, .25 }) ||
    replacedImage.GetProperty("frameStyle").GetProperty("outline").GetProperty("e").GetArrayLength() != 5 ||
    replacedImage.GetProperty("fx").GetDouble() != 87 || replacedImage.GetProperty("fy").GetDouble() != 123)
    throw new InvalidDataException("Lost the mask or changed the cropped frame");
var imageBytes = Call(new { cmd = "media", id = replacedImage.GetProperty("id").GetString() }).Payload;
if (Convert.ToBase64String(imageBytes) != replacementPicture) throw new InvalidDataException("Lost replacement image");
if (PictureField("alt").GetProperty("value").GetString() != "Blue 💧" ||
    PictureField("link").GetProperty("value").GetString() != "https://example.org/blue" ||
    PictureField("rotation").GetProperty("value").GetString() != "30.0")
    throw new InvalidDataException("Lost Pages image description, link or rotation");

EditPicture("cropTop", "0");
var recropped = Call(new { cmd = "save", keep = true });
if (recropped.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Crop required a conversion");
Open(picturePage, recropped.Payload);
if (PictureField("cropTop").GetProperty("value").GetString() != "0.0" ||
    PictureField("cropLeft").GetProperty("value").GetString() != "12.5")
    throw new InvalidDataException("Pages crop changed on save");

const string pageFields = "Fields.pages";
JsonElement[] MarginLabels(JsonElement info) => info.GetProperty("forms").EnumerateArray()
    .Where(f => f.GetProperty("id").GetString()!.StartsWith("margin/")).ToArray();
var labels = MarginLabels(Open(pageFields, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + pageFields)));
string[] newLabels = ["📘 第", "頁 / 全"];
for (int i = 0; i < newLabels.Length; i++)
    Call(new { cmd = "fillForm", id = labels[i].GetProperty("id").GetString(), value = newLabels[i] });
var savedLabels = Call(new { cmd = "save", keep = true });
if (savedLabels.Result.GetProperty("format").GetString() != "pages" ||
    !MarginLabels(Open(pageFields, savedLabels.Payload)).Select(f => f.GetProperty("value").GetString()).SequenceEqual(newLabels))
    throw new InvalidDataException("Pages footer labels or page fields changed");

Open("Sample.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Sample.pages"));
foreach (var target in new[] { "https://example.org/score?a=1&b=2", "mailto:scores@example.org", "" })
{
    var linkedBlocks = RenderBlocks();
    var heading = linkedBlocks[0]!["r"]![0]!;
    var linkedCell = FirstRow(linkedBlocks)[0]!["b"]![0]!["r"]![0]!;
    heading["href"] = target;
    linkedCell["href"] = target;
    linkedCell["t"] = "Viola 🎼";
    Call(new { cmd = "edit", blocks = linkedBlocks });
    var linksSave = Call(new { cmd = "save", keep = true });
    if (linksSave.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Expected native links");
    Open("Sample.pages", linksSave.Payload);
    var readLinks = RenderBlocks();
    var cellRun = FirstRow(readLinks)[0]!["b"]![0]!["r"]![0]!;
    if ((readLinks[0]!["r"]![0]!["href"]?.GetValue<string>() ?? "") != target ||
        (cellRun["href"]?.GetValue<string>() ?? "") != target || cellRun["t"]!.GetValue<string>() != "Viola 🎼")
        throw new InvalidDataException("Incorrect Pages link in paragraph or table");
}

Open("Sample.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Sample.pages"));
{
    var paragraphID = RenderBlocks()[0]!["id"]!.GetValue<string>();
    object PositionAt(int o) => new { p = paragraphID, o };
    Call(new { cmd = "comment", op = "add", author = "Ada", text = "Review", a = PositionAt(1), f = PositionAt(6) });
    JsonElement ReopenThread()
    {
        var saved = Call(new { cmd = "save", keep = true });
        if (saved.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Expected native Pages comments");
        return Open("Sample.pages", saved.Payload).GetProperty("comments");
    }
    var cmtCheck = ReopenThread();
    Call(new { cmd = "comment", op = "reply", id = cmtCheck[0].GetProperty("id").GetString(), author = "Bo", text = "Done" });
    cmtCheck = ReopenThread();
    if (cmtCheck[1].GetProperty("quote").GetString() != "uarte" || !cmtCheck[1].GetProperty("reply").GetBoolean()
        || cmtCheck[1].GetProperty("author").GetString() != "Bo") throw new InvalidDataException("Lost Pages reply");
    Call(new { cmd = "comment", op = "delete", id = cmtCheck[1].GetProperty("id").GetString() });
    if (ReopenThread().GetArrayLength() != 1) throw new InvalidDataException("Deleted reply returned");
}
Open("Sample.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/Sample.pages"));
var bookmarkParagraph = RenderBlocks()[0]!["id"]!.GetValue<string>();
object MarkPosition(int offset) => new { p = bookmarkParagraph, o = offset };
Call(new { cmd = "bookmark", op = "add", name = "Place", a = MarkPosition(1), f = MarkPosition(4) });
Call(new { cmd = "bookmark", op = "add", name = "Point", a = MarkPosition(7), f = MarkPosition(7) });
foreach (var expected in new[] { "Place", "Here" })
{
    if (expected == "Here") Call(new { cmd = "bookmark", op = "rename", name = "Place", value = expected });
    var marked = Call(new { cmd = "save", keep = true });
    if (marked.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Expected native bookmarks");
    var marks = Open("Sample.pages", marked.Payload).GetProperty("bookmarks");
    var target = Call(new { cmd = "bookmarkTarget", name = expected.ToLowerInvariant() }).Result;
    if (target.GetProperty("p").GetString() != marks[0].GetProperty("p").GetString() || target.GetProperty("o").GetInt32() != 1)
        throw new InvalidDataException("Wrong internal link destination");
    if (marks.GetArrayLength() != 2 || marks[0].GetProperty("name").GetString() != expected ||
        marks[0].GetProperty("o").GetInt32() != 1 || marks[1].GetProperty("o").GetInt32() != 7)
        throw new InvalidDataException("Moved or renamed Pages bookmark");
}

const string shared = "SharedCells.pages";
Open(shared, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + shared));
JsonArray RenderBlocks() => JsonNode.Parse(Call(new { cmd = "render" }).Result.GetProperty("blocks").GetRawText())!.AsArray();
JsonArray FirstRow(JsonArray content) => content.First(b => b?["rows"] != null)!["rows"]![0]!["c"]!.AsArray();
var sharedBlocks = RenderBlocks();
FirstRow(sharedBlocks)[1]!["b"]![0]!["r"]![0]!["t"] = "別の値";
Call(new { cmd = "edit", blocks = sharedBlocks });
var nativeSave = Call(new { cmd = "save", keep = true });
if (nativeSave.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Expected native Pages save");
Open(shared, nativeSave.Payload);
var values = FirstRow(RenderBlocks()).Select(c => c!["b"]![0]!["r"]![0]!["t"]!.GetValue<string>());
if (!values.SequenceEqual(new[] { "Shared", "別の値" })) throw new InvalidDataException("Shared cell edit affected another cell");

const string numeric = "Formats.pages";
Open(numeric, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + numeric));
var numericBlocks = RenderBlocks();
JsonNode NumericRun(JsonArray content, int row, int column) =>
    content.First(b => b?["rows"] != null)!["rows"]![row]!["c"]![column]!["b"]![0]!["r"]![0]!;
NumericRun(numericBlocks, 1, 1)["t"] = "-10.5";
NumericRun(numericBlocks, 1, 3)["t"] = "50%";
Call(new { cmd = "edit", blocks = numericBlocks });
var numericSave = Call(new { cmd = "save", keep = true });
if (numericSave.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Expected Pages number save");
Open(numeric, numericSave.Payload);
var updated = RenderBlocks();
if (NumericRun(updated, 3, 3)["t"]!.GetValue<string>() != "62.5%" || NumericRun(updated, 3, 4)["t"]!.GetValue<string>() != "100088")
    throw new InvalidDataException("Pages formula totals did not follow input changes");

foreach (var (amount, percentage, expected) in new[] { ("", "", "12.5%"), ("$42.00", "40%", "52.5%") })
{
    var inputs = RenderBlocks();
    NumericRun(inputs, 1, 2)["t"] = amount;
    NumericRun(inputs, 1, 3)["t"] = percentage;
    Call(new { cmd = "edit", blocks = inputs });
    var native = Call(new { cmd = "save", keep = true });
    if (native.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Converted a cleared Pages cell");
    Open(numeric, native.Payload);
    var output = RenderBlocks();
    if (NumericRun(output, 1, 2)["t"]!.GetValue<string>() != amount || NumericRun(output, 3, 3)["t"]!.GetValue<string>() != expected)
        throw new InvalidDataException("Pages input format or total changed");
}

foreach (var (placedName, left, top) in new[] { ("Placed09.pages", 144, 235.5), ("LayoutTable.pages", 99, 177.0), ("GroupedTable.pages", 124, 209.0), ("RotatedTable.pages", 124, 209.0) })
{
    Open(placedName);
    var wordCopy = Call(new { cmd = "save", format = "docx" });
    Open("Placed.docx", wordCopy.Payload);
    var anchor = Call(new { cmd = "render" }).Result.GetProperty("blocks")[1].GetProperty("position");
    if (placedName == "RotatedTable.pages" && anchor.GetProperty("rotation").GetDouble() != 30)
        throw new InvalidDataException("Lost the table rotation");
    if (anchor.GetProperty("x").GetDouble() != left || anchor.GetProperty("y").GetDouble() != top ||
        anchor.GetProperty("horizontal").GetString() != "page" || anchor.GetProperty("vertical").GetString() != "page")
        throw new InvalidDataException($"Table placement changed in {placedName}");
}

Open("LayoutTable.pages");
Call(new { cmd = "pageSetup", width = 720, left = 90 });
var layoutBlocks = RenderBlocks();
NumericRun(layoutBlocks, 1, 1)["t"] = "100";
Call(new { cmd = "edit", blocks = layoutBlocks });
var savedLayout = Call(new { cmd = "save", keep = true });
if (savedLayout.Result.GetProperty("format").GetString() != "pages")
    throw new InvalidDataException("Converted a Pages layout with no text storage");
Open("LayoutTable.pages", savedLayout.Payload);
var layoutResult = RenderBlocks();
var layoutSetup = Call(new { cmd = "info" }).Result.GetProperty("pageSetup");
if (layoutSetup.GetProperty("width").GetDouble() != 720 || layoutSetup.GetProperty("left").GetDouble() != 90)
    throw new InvalidDataException("Lost page dimensions when saving placed table");
if (NumericRun(layoutResult, 3, 4)["t"]!.GetValue<string>() != "100198.5" ||
    layoutResult[1]!["position"]!["y"]!.GetValue<double>() != 177)
    throw new InvalidDataException("Placed table lost its total or position");

const string lookupName = "Lookup.pages";
Open(lookupName);
foreach (var (column, input, expected) in new[] { (0, "B", "4938"), (1, "100", "2669"), (0, "A", "100198.5") })
{
    var edits = RenderBlocks();
    NumericRun(edits, 1, column)["t"] = input;
    Call(new { cmd = "edit", blocks = edits });
    var savedLookup = Call(new { cmd = "save", keep = true });
    if (savedLookup.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Converted lookup table");
    Open(lookupName, savedLookup.Payload);
    if (NumericRun(RenderBlocks(), 3, 4)["t"]!.GetValue<string>() != expected)
        throw new InvalidDataException("Stale lookup total");
}
Console.WriteLine("Recalculated Pages lookup keys, amounts and dependent totals");

const string criteria = "Criteria.pages";
Open(criteria);
foreach (int? numberStart in new int?[] { 8, 0, null })
{
    Call(new { cmd = "pageSetup", numberSection = 0, numberStart });
    var numbered = Call(new { cmd = "save", keep = true });
    if (numbered.Result.GetProperty("format").GetString() != "pages")
        throw new InvalidDataException("Page numbering forced a Word copy");
    Open(criteria, numbered.Payload);
    var start = Call(new { cmd = "info" }).Result.GetProperty("pageSetup").GetProperty("numberStarts")[0];
    if (numberStart == null ? start.ValueKind != JsonValueKind.Null : start.GetInt32() != numberStart)
        throw new InvalidDataException("Lost the section's page number start");
}
Console.WriteLine("Pages retained page number restarts and continuous numbering");
Open(criteria);
foreach (var (tag, expected) in new[] { ("B", "202666"), ("A", "101333") })
{
    var edits = RenderBlocks();
    NumericRun(edits, 1, 0)["t"] = tag;
    Call(new { cmd = "edit", blocks = edits });
    var savedCriteria = Call(new { cmd = "save", keep = true });
    if (savedCriteria.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Converted SUMIF");
    Open(criteria, savedCriteria.Payload);
    if (NumericRun(RenderBlocks(), 3, 4)["t"]!.GetValue<string>() != expected)
        throw new InvalidDataException("Stale SUMIF after changing a row label");
}

const string conditional = "Conditional.pages";
Open(conditional);
foreach (var (input, expected, sum) in new[] { ("100", "1135", "99999"), ("2000", "3234.5", "102098.5") })
{
    var edited = RenderBlocks();
    NumericRun(edited, 1, 1)["t"] = input;
    Call(new { cmd = "edit", blocks = edited });
    var output = Call(new { cmd = "save", keep = true });
    if (output.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Converted a Pages IF formula");
    Open(conditional, output.Payload);
    var rowsAfterEdit = RenderBlocks();
    if (NumericRun(rowsAfterEdit, 1, 4)["t"]!.GetValue<string>() != expected ||
        NumericRun(rowsAfterEdit, 3, 4)["t"]!.GetValue<string>() != sum)
        throw new InvalidDataException("Stale Pages IF result or dependent sum");
}

const string arithmetic = "Arithmetic.pages";
Open(arithmetic, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + arithmetic));
var calculations = RenderBlocks();
NumericRun(calculations, 1, 1)["t"] = "100";
Call(new { cmd = "edit", blocks = calculations });
var calculated = Call(new { cmd = "save", keep = true });
if (calculated.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Arithmetic needs native save");
Open(arithmetic, calculated.Payload);
var totals = RenderBlocks();
if (NumericRun(totals, 1, 4)["t"]!.GetValue<string>() != "3603.5" || NumericRun(totals, 3, 4)["t"]!.GetValue<string>() != "102467.5")
    throw new InvalidDataException("Dependent Pages totals are stale");
Console.WriteLine("Recalculated the Pages expression and its dependent total");
foreach (var operation in new[] { "rowBelow", "columnAfter" })
{
    var target = NativeRows()[1].GetProperty("c")[1].GetProperty("id").GetString();
    Call(new { cmd = "table", cell = target, op = operation });
    var moved = Call(new { cmd = "save", keep = true });
    if (moved.Result.GetProperty("format").GetString() != "pages") throw new InvalidDataException("Converted a moved Pages formula");
    Open(arithmetic, moved.Payload);
}
var resized = RenderBlocks();
NumericRun(resized, 1, 1)["t"] = "2000";
Call(new { cmd = "edit", blocks = resized });
Reopen(arithmetic);
if (NumericRun(RenderBlocks(), 4, 5)["t"]!.GetValue<string>() != "102098.5")
    throw new InvalidDataException("Moved Pages references point to the wrong input");

Open("BlankPages.pages");
var blankLayout = Call(new { cmd = "render" }).Result.GetProperty("blocks");
if (blankLayout.GetArrayLength() != 5 || blankLayout[1].GetProperty("r")[0].GetProperty("fixedPage").GetInt32() != 1 ||
    blankLayout[3].GetProperty("r")[0].GetProperty("fixedPage").GetInt32() != 3)
    throw new InvalidDataException("Blank layout pages were lost");

Open("FloatingObjects.pages", File.ReadAllBytes("Apple/LibrettoTests/Resources/FloatingObjects.pages"));
var fixedPages = Call(new { cmd = "render" }).Result.GetProperty("blocks")[0].GetProperty("r").EnumerateArray()
    .Where(r => r.TryGetProperty("fixedPage", out _)).Select(r => r.GetProperty("fixedPage").GetInt32());
if (!fixedPages.SequenceEqual(new[] { 0, 0, 0, 1 }))
    throw new InvalidDataException("Lost page anchors for floating Pages drawings");

const string pages = "TwoPages.pages";
var boxes = Open(pages, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + pages)).GetProperty("forms");
var box = boxes.EnumerateArray().Single(f => f.GetProperty("value").GetString() == "Second page box");
Call(new { cmd = "fillForm", id = box.GetProperty("id").GetString(), value = "Edited 🎼" });
var layoutSave = Call(new { cmd = "save", keep = true });
if (layoutSave.Result.GetProperty("format").GetString() != "pages")
    throw new InvalidDataException("Text box edits should save in Pages format");
Open(pages, layoutSave.Payload);
var converted = Call(new { cmd = "save", format = "docx", keep = true });
Open("TwoPages.docx", converted.Payload);
var blocks = Call(new { cmd = "render" }).Result.GetProperty("blocks");
var first = blocks[0].GetProperty("r");
var second = blocks[1].GetProperty("r");
if (first[0].GetProperty("text").GetString() != "First page box" ||
    first[0].GetProperty("fy").GetDouble() != 300 ||
    first[1].GetProperty("k").GetString() != "page" ||
    second[0].GetProperty("text").GetString() != "Edited 🎼" ||
    second[0].GetProperty("fy").GetDouble() != 72)
    throw new InvalidDataException("Page layout changed on reopen");
Console.WriteLine("Both Pages text boxes retained their positions");

var scratch = Directory.CreateTempSubdirectory();
try
{
    const string file = "NestedInline.docx";
    var path = Path.Combine(scratch.FullName, file);
    var id = Open(file).GetProperty("forms")[0].GetProperty("id").GetString();
    var original = File.ReadAllBytes(Path.Combine(args[1], file));
    await Libretto.DocumentOutput.Write(path, original);
    Call(new { cmd = "fillForm", id, value = "First" });
    var snapshot = Call(new { cmd = "save", keep = true });
    if (snapshot.State?.Edited != true) throw new InvalidDataException("Save cleared pending edits before writing");
    try
    {
        await Libretto.DocumentOutput.Write(path, snapshot.Payload!, new CancellationToken(true));
        throw new InvalidDataException("Cancelled save succeeded");
    }
    catch (OperationCanceledException) { }
    if (!File.ReadAllBytes(path).SequenceEqual(original) || scratch.GetFiles().Length != 1)
        throw new InvalidDataException("Cancelled save affected destination");
    try
    {
        await Libretto.DocumentOutput.Replace(path, async temporary =>
        {
            await File.WriteAllTextAsync(temporary, "partial output");
            throw new InvalidDataException();
        });
        throw new InvalidOperationException("Incomplete export succeeded");
    }
    catch (InvalidDataException) { }
    if (!File.ReadAllBytes(path).SequenceEqual(original) || scratch.GetFiles().Length != 1)
        throw new InvalidDataException("Incomplete export affected destination");
    var current = Call(new { cmd = "info" }).Result.GetProperty("forms")[0].GetProperty("id").GetString();
    Call(new { cmd = "fillForm", id = current, value = "Second" });
    await Libretto.DocumentOutput.Write(path, snapshot.Payload!);
    var confirmed = Call(new { cmd = "saved", revision = snapshot.Result.GetProperty("revision").GetString() });
    if (confirmed.Result.GetBoolean() || confirmed.State?.Edited != true)
        throw new InvalidDataException("Older save cleared newer edits");
    CheckText("By Second!");
    Open(file, File.ReadAllBytes(path));
    CheckText("By First!");
    Console.WriteLine("Cancelled and overlapping saves preserved the correct revisions");
}
finally
{
    scratch.Delete(recursive: true);
}
