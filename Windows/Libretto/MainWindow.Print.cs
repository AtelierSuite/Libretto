using Microsoft.Graphics.Canvas.Printing;
using Windows.Foundation;
using Windows.Graphics.Printing;

namespace Libretto;

public sealed partial class MainWindow
{
    PrintManager? printManager;
    CanvasPrintDocument? printDocument;

    async Task Print()
    {
        if (!view.HasDocument) return;
        await view.Flush();
        await view.PreparePaperColours();
        try
        {
            if (printManager == null)
            {
                printManager = PrintManagerInterop.GetForWindow(Handle);
                printManager.PrintTaskRequested += OnPrintTaskRequested;
            }
            printDocument?.Dispose();
            printDocument = MakePrintDocument();
            await PrintManagerInterop.ShowPrintUIForWindowAsync(Handle);
        }
        catch (Exception error)
        {
            view.EndPrint();
            await ShowMessage(error.Message);
        }
    }

    CanvasPrintDocument MakePrintDocument()
    {
        var document = new CanvasPrintDocument();
        document.PrintTaskOptionsChanged += (sender, args) =>
        {
            var count = view.BeginPrint(args.PrintTaskOptions.GetPageDescription(1).PageSize);
            sender.SetPageCount((uint)Math.Max(1, count));
            sender.InvalidatePreview();
        };
        document.Preview += (_, args) => view.DrawPrintPage(args.DrawingSession, (int)args.PageNumber - 1);
        document.Print += (_, args) =>
        {
            var count = view.BeginPrint(args.PrintTaskOptions.GetPageDescription(1).PageSize);
            for (var index = 0; index < count; index++)
            {
                using var session = args.CreateDrawingSession();
                view.DrawPrintPage(session, index);
            }
        };
        return document;
    }

    void OnPrintTaskRequested(PrintManager sender, PrintTaskRequestedEventArgs args)
    {
        var size = view.FirstPageSize;
        var task = args.Request.CreatePrintTask(Path.GetFileNameWithoutExtension(fileName), request =>
        {
            if (printDocument != null) request.SetSource(printDocument);
        });
        try
        {
            task.Options.Orientation = size.Width > size.Height ? PrintOrientation.Landscape : PrintOrientation.Portrait;
            if (Paper(size) is { } media) task.Options.MediaSize = media;
        }
        catch
        {
        }
        task.Completed += (_, _) => DispatcherQueue.TryEnqueue(view.EndPrint);
    }

    /// The paper a page of this size is, among those printers name.
    static PrintMediaSize? Paper(Size size)
    {
        var shorter = Math.Min(size.Width, size.Height) * 0.75;
        var longer = Math.Max(size.Width, size.Height) * 0.75;
        bool Is(double width, double height) => Math.Abs(shorter - width) < 3 && Math.Abs(longer - height) < 3;
        if (Is(595.3, 841.9)) return PrintMediaSize.IsoA4;
        if (Is(612, 792)) return PrintMediaSize.NorthAmericaLetter;
        if (Is(612, 1008)) return PrintMediaSize.NorthAmericaLegal;
        if (Is(841.9, 1190.6)) return PrintMediaSize.IsoA3;
        if (Is(419.5, 595.3)) return PrintMediaSize.IsoA5;
        return null;
    }

    async Task ExportPdf()
    {
        if (!view.HasDocument) return;
        var picker = new Windows.Storage.Pickers.FileSavePicker { SuggestedFileName = Path.GetFileNameWithoutExtension(fileName) };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, Handle);
        picker.FileTypeChoices.Add("PDF", new List<string> { ".pdf" });
        var file = await picker.PickSaveFileAsync();
        view.FocusEditor();
        if (file == null) return;
        var problem = await WritePdf(file.Path);
        if (problem != null) await ShowMessage(problem.Length > 0 ? Loc.T("Windows.PDF.Failed") + "\n" + problem : Loc.T("Windows.PDF.Failed"));
    }

    /// Nil when the PDF was written, or what went wrong.
    async Task<string?> WritePdf(string path)
    {
        await view.Flush();
        await view.PreparePaperColours();
        try
        {
            var count = view.BeginPrint(view.FirstPageSize);
            if (count == 0 || (documentPath != null &&
                string.Equals(Path.GetFullPath(documentPath), Path.GetFullPath(path), StringComparison.OrdinalIgnoreCase))) return "";
            await DocumentOutput.Replace(path, async temporary =>
            {
                Pages.PaperPrinter.Print(
                    Pages.PaperPrinter.PdfPrinter, Path.GetFileNameWithoutExtension(fileName), temporary, count, view.SheetSize,
                    (session, index) => view.DrawPrintPage(session, index, view.SheetSize(index)));
                if (!await Pages.PaperPrinter.Finished(temporary)) throw new InvalidDataException();
            });
            return null;
        }
        catch (Exception error)
        {
            return error.Message;
        }
        finally
        {
            view.EndPrint();
        }
    }

    /// `Libretto.exe file --pdf out.pdf` converts without showing the document for editing.
    async Task ConvertToPdf(string path)
    {
        var problem = await WritePdf(Path.GetFullPath(path));
        Environment.Exit(problem == null ? 0 : 1);
    }
}
