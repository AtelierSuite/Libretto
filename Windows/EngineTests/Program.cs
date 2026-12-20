using System.Runtime.InteropServices;
using System.Text.Json;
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

Fill("NestedInline.docx", "Zoë 🎼", "By Zoë 🎼!");
Fill("LegacyDate.docx", "2024-02-29", "29/02/2024");

const string pages = "TwoPages.pages";
Open(pages, File.ReadAllBytes("Apple/LibrettoTests/Resources/" + pages));
Reopen(pages);
var blocks = Call(new { cmd = "render" }).Result.GetProperty("blocks");
var first = blocks[0].GetProperty("r");
var second = blocks[1].GetProperty("r");
if (first[0].GetProperty("text").GetString() != "First page box" ||
    first[0].GetProperty("fy").GetDouble() != 300 ||
    first[1].GetProperty("k").GetString() != "page" ||
    second[0].GetProperty("text").GetString() != "Second page box" ||
    second[0].GetProperty("fy").GetDouble() != 72)
    throw new InvalidDataException("Page layout changed on reopen");
Console.WriteLine("Both Pages text boxes retained their positions");
