using System.Collections.Concurrent;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.UI.Dispatching;

namespace Libretto.Engine;

/// The Swift engine (LibrettoCore.dll, built from Engine/LibrettoBridge), driven with
/// the same JSON requests the web app sends its worker.
public sealed partial class EngineClient
{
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
}
