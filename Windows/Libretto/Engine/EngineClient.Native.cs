using System.Runtime.InteropServices;
using System.Text.Json;

namespace Libretto.Engine;

public sealed class EngineResult
{
    public bool Ok;
    public string? Error;
    public JsonElement Result;
    public byte[]? Payload;
    public EngineState? State;
}

public sealed record EngineState(int Version, bool Edited, bool CanUndo, bool CanRedo);

public sealed unsafe partial class EngineClient
{
    const string Library = "LibrettoCore";

    [DllImport(Library)] static extern int libretto_call(byte* request, int requestLength, byte* input, int inputLength);
    [DllImport(Library)] static extern IntPtr libretto_response_pointer();
    [DllImport(Library)] static extern int libretto_response_length();
    [DllImport(Library)] static extern IntPtr libretto_payload_pointer();
    [DllImport(Library)] static extern int libretto_payload_length();

    internal static EngineResult Invoke(byte[] request, byte[]? payload)
    {
        fixed (byte* requestPointer = request)
        fixed (byte* payloadPointer = payload)
        {
            libretto_call(requestPointer, request.Length, payloadPointer, payload?.Length ?? 0);
        }
        var response = new byte[libretto_response_length()];
        Marshal.Copy(libretto_response_pointer(), response, 0, response.Length);
        using var document = JsonDocument.Parse(response);
        var root = document.RootElement;
        var result = new EngineResult { Ok = root.GetProperty("ok").GetBoolean() };
        if (root.TryGetProperty("error", out var error)) result.Error = error.GetString();
        if (root.TryGetProperty("result", out var value)) result.Result = value.Clone();
        if (root.TryGetProperty("state", out var state))
        {
            result.State = new EngineState(
                state.GetProperty("version").GetInt32(), state.GetProperty("edited").GetBoolean(),
                state.GetProperty("canUndo").GetBoolean(), state.GetProperty("canRedo").GetBoolean());
        }
        var payloadLength = libretto_payload_length();
        if (payloadLength > 0)
        {
            result.Payload = new byte[payloadLength];
            Marshal.Copy(libretto_payload_pointer(), result.Payload, 0, payloadLength);
        }
        return result;
    }
}
