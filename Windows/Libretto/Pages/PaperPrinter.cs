using System.Runtime.InteropServices;
using Microsoft.Graphics.Canvas;
using Windows.Foundation;

namespace Libretto.Pages;

/// Sends pages to a printer without its dialog, as Direct2D prints them. Given a file, the printer's driver writes
/// there instead: with Microsoft Print to PDF, that is how a PDF is made.
static class PaperPrinter
{
    public const string PdfPrinter = "Microsoft Print to PDF";

    [StructLayout(LayoutKind.Sequential)]
    struct SizeF
    {
        public float Width, Height;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int GetNativeResource(IntPtr self, IntPtr device, float dpi, in Guid iid, out IntPtr resource);
    [UnmanagedFunctionPointer(CallingConvention.StdCall, CharSet = CharSet.Unicode)]
    delegate int CreateTarget(IntPtr self, string printer, string job, IntPtr output, IntPtr ticket, out IntPtr target);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int CreatePrintControl(IntPtr self, IntPtr imaging, IntPtr target, IntPtr properties, out IntPtr control);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int AddPage(IntPtr self, IntPtr commandList, SizeF size, IntPtr ticket, IntPtr tag1, IntPtr tag2);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int Close(IntPtr self);

    [DllImport("ole32.dll")]
    static extern int CoCreateInstance(in Guid clsid, IntPtr outer, uint context, in Guid iid, out IntPtr result);
    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    static extern int SHCreateStreamOnFileEx(string file, uint mode, uint attributes, [MarshalAs(UnmanagedType.Bool)] bool create, IntPtr template, out IntPtr stream);

    static readonly Guid WrapperNative = new("5F10688D-EA55-4D55-A3B0-4DDB55C0C20A");
    static readonly Guid D2DDevice = new("47dd575d-ac05-4cdd-8049-9b02cd16f44c");
    static readonly Guid D2DCommandList = new("b4f34a19-2383-4d76-94f6-ec343657c3dc");
    static readonly Guid ImagingFactoryClass = new("cacaf262-9370-4615-a13b-9f5539da4c0a");
    static readonly Guid ImagingFactory = new("ec5ec8a9-c395-4314-9c77-54d7a935ff70");
    static readonly Guid TargetFactoryClass = new("348ef17d-6c81-4982-92b4-ee188a43867a");
    static readonly Guid TargetFactory = new("d2959bf7-b31b-4a3d-9600-712eb1335ba4");

    static T Method<T>(IntPtr instance, int slot) where T : Delegate =>
        Marshal.GetDelegateForFunctionPointer<T>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(instance), slot * IntPtr.Size));

    static void Check(int result)
    {
        if (result < 0) Marshal.ThrowExceptionForHR(result);
    }

    /// What Direct2D knows a Win2D object as.
    static IntPtr Native(object wrapper, IntPtr device, Guid iid)
    {
        var unknown = WinRT.MarshalInspectable<object>.FromManaged(wrapper);
        try
        {
            var kind = WrapperNative;
            Check(Marshal.QueryInterface(unknown, in kind, out var native));
            try
            {
                Check(Method<GetNativeResource>(native, 3)(native, device, 96, in iid, out var resource));
                return resource;
            }
            finally
            {
                Marshal.Release(native);
            }
        }
        finally
        {
            Marshal.Release(unknown);
        }
    }

    public static void Print(string printer, string job, string? outputPath, int count, Func<int, Size> sizeOf, Action<CanvasDrawingSession, int> draw)
    {
        var device = CanvasDevice.GetSharedDevice();
        var owned = new List<IntPtr>();
        try
        {
            var canvasDevice = WinRT.MarshalInspectable<object>.FromManaged(device);
            owned.Add(canvasDevice);
            var d2d = Native(device, IntPtr.Zero, D2DDevice);
            owned.Add(d2d);
            Check(CoCreateInstance(in ImagingFactoryClass, IntPtr.Zero, 1, in ImagingFactory, out var imaging));
            owned.Add(imaging);
            Check(CoCreateInstance(in TargetFactoryClass, IntPtr.Zero, 1, in TargetFactory, out var factory));
            owned.Add(factory);
            var stream = IntPtr.Zero;
            if (outputPath != null)
            {
                Check(SHCreateStreamOnFileEx(outputPath, 0x1012, 0x80, true, IntPtr.Zero, out stream));
                owned.Add(stream);
            }
            Check(Method<CreateTarget>(factory, 3)(factory, printer, job, stream, IntPtr.Zero, out var target));
            owned.Add(target);
            Check(Method<CreatePrintControl>(d2d, 5)(d2d, imaging, target, IntPtr.Zero, out var control));
            owned.Add(control);
            for (var index = 0; index < count; index++)
            {
                var size = sizeOf(index);
                using var list = new CanvasCommandList(device);
                using (var session = list.CreateDrawingSession()) draw(session, index);
                var commands = Native(list, canvasDevice, D2DCommandList);
                try
                {
                    Method<Close>(commands, 5)(commands);
                    Check(Method<AddPage>(control, 3)(control, commands, new SizeF { Width = (float)size.Width, Height = (float)size.Height }, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero));
                }
                finally
                {
                    Marshal.Release(commands);
                }
            }
            Check(Method<Close>(control, 4)(control));
        }
        finally
        {
            for (var index = owned.Count - 1; index >= 0; index--) Marshal.Release(owned[index]);
        }
    }

    /// Waits for the driver to finish writing a PDF.
    public static async Task<bool> Finished(string path, int seconds = 90)
    {
        long last = -1;
        for (var tick = 0; tick < seconds * 4; tick++)
        {
            await Task.Delay(250);
            try
            {
                var length = new FileInfo(path).Length;
                if (length > 0 && length == last)
                {
                    using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None);
                    var tail = new byte[(int)Math.Min(64, length)];
                    file.Seek(-tail.Length, SeekOrigin.End);
                    file.ReadExactly(tail);
                    if (System.Text.Encoding.ASCII.GetString(tail).Contains("%%EOF")) return true;
                }
                last = length;
            }
            catch (IOException)
            {
            }
        }
        return false;
    }
}
