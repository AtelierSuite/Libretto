namespace Libretto;

internal static class DocumentOutput
{
    public static Task Write(string path, byte[] bytes, CancellationToken cancellation = default) =>
        Replace(path, async temporary =>
        {
            await using var stream = new FileStream(temporary, FileMode.Truncate, FileAccess.Write, FileShare.None,
                bufferSize: 65536, useAsync: true);
            await stream.WriteAsync(bytes, cancellation);
            await stream.FlushAsync(cancellation);
            stream.Flush(flushToDisk: true);
            cancellation.ThrowIfCancellationRequested();
        });

    public static async Task Replace(string path, Func<string, Task> produce)
    {
        var destination = Path.GetFullPath(path);
        var temporary = Path.Combine(Path.GetDirectoryName(destination)!, Path.GetRandomFileName());
        using (new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { }
        try
        {
            await produce(temporary);
            if (File.Exists(destination)) File.Replace(temporary, destination, null);
            else File.Move(temporary, destination);
        }
        catch
        {
            try { File.Delete(temporary); } catch (IOException) { }
            throw;
        }
    }
}
