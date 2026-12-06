using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Dispatching;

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

/// The Swift engine (LibrettoCore.dll, built from Engine/LibrettoBridge), driven with
/// the same JSON requests the web app sends its worker.
public sealed unsafe class EngineClient
{
    const string Library = "LibrettoCore";

    [DllImport(Library)] static extern int libretto_call(byte* request, int requestLength, byte* input, int inputLength);
    [DllImport(Library)] static extern IntPtr libretto_response_pointer();
    [DllImport(Library)] static extern int libretto_response_length();
    [DllImport(Library)] static extern IntPtr libretto_payload_pointer();
    [DllImport(Library)] static extern int libretto_payload_length();

    readonly BlockingCollection<Action> queue = new();
    readonly DispatcherQueue ui;

    public EngineState? State { get; private set; }
    public event Action<EngineState>? StateChanged;

    public EngineClient(DispatcherQueue ui)
    {
        this.ui = ui;
        // Reading a deeply nested document recurses.
        var thread = new Thread(Run, 256 * 1024 * 1024) { IsBackground = true, Name = "Libretto engine" };
        thread.Start();
    }

    void Run()
    {
        foreach (var work in queue.GetConsumingEnumerable()) work();
    }

    public Task<EngineResult> Call(string command, JsonObject? arguments = null, byte[]? payload = null)
    {
        var request = arguments ?? new JsonObject();
        request["cmd"] = command;
        var json = Encoding.UTF8.GetBytes(request.ToJsonString());
        var completion = new TaskCompletionSource<EngineResult>();
        queue.Add(() =>
        {
            EngineResult result;
            try
            {
                result = Invoke(json, payload);
            }
            catch (Exception error)
            {
                result = new EngineResult { Ok = false, Error = error.Message };
            }
            ui.TryEnqueue(() =>
            {
                if (result.State != null && result.State != State)
                {
                    State = result.State;
                    StateChanged?.Invoke(result.State);
                }
                completion.SetResult(result);
            });
        });
        return completion.Task;
    }

    static EngineResult Invoke(byte[] request, byte[]? payload)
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
