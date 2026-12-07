using System.Text.Json.Serialization;

namespace Libretto;

[JsonSerializable(typeof(List<string>))]
[JsonSerializable(typeof(Dictionary<string, string>))]
internal partial class AppJson : JsonSerializerContext;
