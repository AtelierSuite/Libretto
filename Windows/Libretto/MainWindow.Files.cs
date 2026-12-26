using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;

namespace Libretto;

public sealed partial class MainWindow
{
    bool saving;
    const int RecentLimit = 10;
    static readonly string RecentStore = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Libretto", "recent.json");
    readonly MenuFlyoutSubItem recentItem = new();
    List<string> recents = LoadRecents();

    static List<string> LoadRecents()
    {
        try
        {
            return JsonSerializer.Deserialize(File.ReadAllText(RecentStore), AppJson.Default.ListString) ?? new();
        }
        catch
        {
            return new();
        }
    }

    void NoteRecent(string path)
    {
        recents.RemoveAll(entry => string.Equals(entry, path, StringComparison.OrdinalIgnoreCase));
        recents.Insert(0, path);
        if (recents.Count > RecentLimit) recents.RemoveRange(RecentLimit, recents.Count - RecentLimit);
        StoreRecents();
    }

    void StoreRecents()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(RecentStore)!);
            File.WriteAllText(RecentStore, JsonSerializer.Serialize(recents, AppJson.Default.ListString));
        }
        catch
        {
        }
        ShowRecents();
    }

    void ShowRecents()
    {
        recentItem.Text = Loc.T("Mac.Menu.OpenRecent");
        recentItem.Items.Clear();
        foreach (var path in recents)
        {
            var item = Item(Path.GetFileName(path), () => _ = Replacing(() => OpenRecent(path)));
            ToolTipService.SetToolTip(item, path);
            recentItem.Items.Add(item);
        }
        if (recents.Count > 0) recentItem.Items.Add(new MenuFlyoutSeparator());
        var clear = Item(Loc.T("Mac.Menu.ClearRecent"), () => { recents.Clear(); StoreRecents(); });
        clear.IsEnabled = recents.Count > 0;
        recentItem.Items.Add(clear);
    }

    async Task OpenRecent(string path)
    {
        if (!File.Exists(path))
        {
            recents.Remove(path);
            StoreRecents();
        }
        await Open(path);
        view.FocusEditor();
    }

    static string FormatLabel(string key) => key switch
    {
        "docx" => Plain(Loc.T("Web.Export.Word")),
        "docm" => Plain(Loc.T("Web.Export.MacroWord")),
        "md" => Plain(Loc.T("Web.Export.Markdown")),
        "pages" => Plain(Loc.T("Web.Export.Pages")),
        "txt" => Plain(Loc.T("Web.Export.PlainText")),
        _ => Loc.T("Web.FileType.SourceCode"),
    };

    IntPtr Handle => WinRT.Interop.WindowNative.GetWindowHandle(this);

    /// Whether the document can go: it has no changes, they were saved, or the user chose to lose them.
    async Task<bool> ConfirmDiscard()
    {
        if (prompting || saving) return false;
        await view.Flush();
        await engine.Call("info");
        if (engine.State?.Edited != true) return true;
        prompting = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot, Title = Loc.T("Windows.Unsaved.Title", fileName), Content = Loc.T("Windows.Unsaved.Message"),
                PrimaryButtonText = Loc.T("Web.Menu.Save"), SecondaryButtonText = Loc.T("Windows.Unsaved.DontSave"),
                CloseButtonText = Loc.T("Web.Common.Cancel"), DefaultButton = ContentDialogButton.Primary, RequestedTheme = Root.ActualTheme,
            };
            return await dialog.ShowAsync() switch
            {
                ContentDialogResult.Primary => await Save(false),
                ContentDialogResult.Secondary => true,
                _ => false,
            };
        }
        catch
        {
            return false;
        }
        finally
        {
            prompting = false;
        }
    }

    async Task Replacing(Func<Task> action)
    {
        if (await ConfirmDiscard()) await action();
    }

    async void RequestClose()
    {
        if (!await ConfirmDiscard()) return;
        closeConfirmed = true;
        Close();
    }

    async Task NewDocument(bool text)
    {
        documentPath = null;
        await engine.Call("new", new JsonObject { ["name"] = Loc.T(text ? "Web.Document.UntitledText" : "Web.Document.Untitled") });
        await Loaded();
    }

    async Task Loaded()
    {
        previewing = false;
        Notice.IsOpen = false;
        HideFind();
        view.ForgetPictures();
        await view.Refresh(keepSelection: false);
        await RefreshInfo();
        view.FocusEditor();
    }

    async Task PickAndOpen()
    {
        var picker = new FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, Handle);
        picker.FileTypeFilter.Add("*");
        foreach (var extension in new[] { ".docx", ".docm", ".pages", ".md", ".txt" }) picker.FileTypeFilter.Add(extension);
        var file = await picker.PickSingleFileAsync();
        if (file != null) await Open(file.Path);
        view.FocusEditor();
    }

    async Task Open(string path, bool converting = false)
    {
        byte[] bytes;
        try
        {
            bytes = await File.ReadAllBytesAsync(path);
        }
        catch (Exception error)
        {
            if (!converting) await ShowMessage(Loc.T("Web.Error.Open", Path.GetFileName(path), error.Message));
            return;
        }
        var result = await engine.Call("open", new JsonObject { ["name"] = Path.GetFileName(path) }, bytes);
        if (!result.Ok)
        {
            if (!converting) await ShowMessage(Loc.T("Web.Error.Open", Path.GetFileName(path), result.Error ?? ""));
            return;
        }
        documentPath = path;
        if (!converting) NoteRecent(path);
        await Loaded();
        var warnings = new List<string>();
        if (Info.ValueKind == JsonValueKind.Object && Info.GetProperty("unsupported").GetArrayLength() > 0)
            warnings.Add(Loc.T("Notice.UnsupportedFeatures.Message"));
        if (view.FontChanges.Count > 0) warnings.Add(Loc.T("Notice.FontChanges"));
        if (warnings.Count > 0) ShowNotice(string.Join(" ", warnings), InfoBarSeverity.Warning);
    }

    List<(string Key, string Extension)> SaveFormats() => Info.ValueKind != JsonValueKind.Object ? new() : Info.GetProperty("saveFormats").EnumerateArray()
        .Select(format => (format.GetProperty("key").GetString()!, format.GetProperty("extension").GetString()!)).ToList();

    async Task<string?> PickSave(IEnumerable<(string Key, string Extension)> formats)
    {
        var picker = new FileSavePicker { SuggestedFileName = Path.GetFileNameWithoutExtension(fileName) };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, Handle);
        foreach (var (key, extension) in formats)
        {
            var label = FormatLabel(key);
            if (!picker.FileTypeChoices.ContainsKey(label)) picker.FileTypeChoices.Add(label, new List<string> { "." + extension });
        }
        var file = await picker.PickSaveFileAsync();
        view.FocusEditor();
        return file?.Path;
    }

    async Task<bool> Write(string path, string format, bool keep)
    {
        await view.Flush();
        var result = await engine.Call("save", new JsonObject { ["format"] = format, ["keep"] = true, ["author"] = AuthorName });
        if (!result.Ok)
        {
            await ShowMessage(result.Error ?? "");
            return false;
        }
        try
        {
            if (result.Payload == null && format is "docx" or "docm" or "pages")
                throw new InvalidDataException();
            await DocumentOutput.Write(path, result.Payload ?? []);
            if (keep) return true;
            await view.Flush();
            var confirmed = await engine.Call("saved", new JsonObject { ["revision"] = result.Result.GetProperty("revision").GetString() });
            return confirmed.Ok && confirmed.Result.GetBoolean();
        }
        catch (Exception error)
        {
            await ShowMessage(error.Message);
            return false;
        }
    }

    /// Writes a copy in another format, leaving the document and what it is saved as alone.
    async Task Export(string format)
    {
        var formats = SaveFormats().Where(entry => entry.Key == format).ToList();
        if (formats.Count == 0) return;
        if (await PickSave(formats) is { } path) await Write(path, format, keep: true);
    }

    async Task<bool> Save(bool choose)
    {
        if (saving) return false;
        saving = true;
        try { return await SaveDocument(choose); }
        finally { saving = false; }
    }

    async Task<bool> SaveDocument(bool choose)
    {
        if (Info.ValueKind == JsonValueKind.Object && Info.GetProperty("format").GetString() == "pages")
        {
            await view.Flush();
            await RefreshInfo();
        }
        var formats = SaveFormats();
        if (formats.Count == 0) return false;
        var path = documentPath;
        var format = formats[0];
        var matches = path != null && string.Equals(Path.GetExtension(path).TrimStart('.'), format.Extension, StringComparison.OrdinalIgnoreCase);
        if (choose || path == null || !matches)
        {
            path = await PickSave(formats);
            if (path == null) return false;
            var extension = Path.GetExtension(path).TrimStart('.');
            format = formats.FirstOrDefault(entry => string.Equals(entry.Extension, extension, StringComparison.OrdinalIgnoreCase), format);
        }
        if (!await Write(path, format.Key, keep: false)) return false;
        documentPath = path;
        NoteRecent(path);
        await engine.Call("rename", new JsonObject { ["name"] = Path.GetFileName(path) });
        await RefreshInfo();
        return true;
    }

    // MARK: - Dialogs

    async Task<ContentDialogResult> Ask(ContentDialog dialog)
    {
        dialog.XamlRoot = Root.XamlRoot;
        dialog.RequestedTheme = Root.ActualTheme;
        try
        {
            return await dialog.ShowAsync();
        }
        catch
        {
            return ContentDialogResult.None;
        }
    }

    Task ShowMessage(string message) => Ask(new ContentDialog { Title = "Libretto", Content = message, CloseButtonText = Loc.T("Common.OK") });

    async Task ShowAbout()
    {
        var version = typeof(MainWindow).Assembly.GetName().Version;
        var panel = new StackPanel { Spacing = 8, MaxWidth = 360 };
        panel.Children.Add(new Image { Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "Libretto.png"))), Width = 64, Height = 64, HorizontalAlignment = HorizontalAlignment.Left });
        panel.Children.Add(new TextBlock { Text = Loc.T("Web.About.Version", version == null ? "" : $"{version.Major}.{version.Minor}"), Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
        await Ask(new ContentDialog { Title = "Libretto", Content = panel, CloseButtonText = Loc.T("Common.OK") });
    }

    async Task ShowUnsupported()
    {
        if (Info.ValueKind != JsonValueKind.Object) return;
        var panel = new StackPanel { Spacing = 10, MaxWidth = 420 };
        void Add(string key, IReadOnlyList<string> items)
        {
            if (items.Count == 0) return;
            panel.Children.Add(new TextBlock { Text = Loc.T(key), TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { Text = string.Join("\n", items.Select(item => "• " + item)), TextWrapping = TextWrapping.Wrap, Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
        }
        List<string> Items(string property) => Info.GetProperty(property).EnumerateArray().Select(item => item.GetString() ?? "").ToList();
        Add("Notice.UnsupportedFeatures.Message", Items("unsupported"));
        Add("Notice.DrawnDifferently.Message", Items("drawnDifferently"));
        Add("Notice.FontChanges", view.FontChanges);
        await Ask(new ContentDialog { Title = Loc.T("Toolbar.UnsupportedFeatures.Label"), Content = new ScrollViewer { Content = panel, MaxHeight = 420 }, CloseButtonText = Loc.T("Common.OK") });
    }

    async Task InsertTable()
    {
        var rows = new NumberBox { Header = Loc.T("Mac.InsertTable.Rows"), Value = 3, Minimum = 1, Maximum = 100, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline };
        var columns = new NumberBox { Header = Loc.T("Mac.InsertTable.Columns"), Value = 3, Minimum = 1, Maximum = 20, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline };
        var panel = new StackPanel { Spacing = 12, MinWidth = 260 };
        panel.Children.Add(rows);
        panel.Children.Add(columns);
        var dialog = new ContentDialog
        {
            Title = Loc.T("Panel.InsertTable.Title"), Content = panel, PrimaryButtonText = Loc.T("InsertTable.Insert"),
            CloseButtonText = Loc.T("Web.Common.Cancel"), DefaultButton = ContentDialogButton.Primary,
        };
        if (await Ask(dialog) != ContentDialogResult.Primary) return;
        await view.InsertTable((int)Math.Clamp(double.IsNaN(rows.Value) ? 3 : rows.Value, 1, 100), (int)Math.Clamp(double.IsNaN(columns.Value) ? 3 : columns.Value, 1, 20));
    }

    internal async Task InsertPicture(string? form = null)
    {
        var picker = new FileOpenPicker { ViewMode = PickerViewMode.Thumbnail };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, Handle);
        foreach (var extension in new[] { ".png", ".jpg", ".jpeg", ".gif" }) picker.FileTypeFilter.Add(extension);
        if (form == null) picker.FileTypeFilter.Add(".bmp");
        var file = await picker.PickSingleFileAsync();
        if (file == null) return;
        try
        {
            await view.InsertPicture(await File.ReadAllBytesAsync(file.Path), form);
        }
        catch (Exception error)
        {
            await ShowMessage(error.Message);
        }
    }

    async Task GoToLine()
    {
        var box = new NumberBox { PlaceholderText = Loc.T("CodeEditor.GoToLine.Placeholder"), Minimum = 1, Maximum = view.LineCount, Value = view.LineColumn.Line };
        var panel = new StackPanel { Spacing = 10, MinWidth = 260 };
        panel.Children.Add(new TextBlock { Text = Loc.T("CodeEditor.GoToLine.Message", view.LineCount), TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(box);
        var dialog = new ContentDialog
        {
            Title = Loc.T("CodeEditor.GoToLine.Title"), Content = panel, PrimaryButtonText = Loc.T("CodeEditor.GoToLine.Go"),
            CloseButtonText = Loc.T("Web.Common.Cancel"), DefaultButton = ContentDialogButton.Primary,
        };
        if (await Ask(dialog) == ContentDialogResult.Primary && !double.IsNaN(box.Value)) view.GoToLine((int)box.Value);
    }

    // MARK: - Find

    readonly TextBox findBox = new() { Width = 220 };
    readonly TextBox replaceBox = new() { Width = 220 };
    readonly TextBlock findCount = new() { VerticalAlignment = VerticalAlignment.Center, MinWidth = 64, Margin = new Thickness(4, 0, 4, 0) };
    readonly StackPanel replaceRow = new() { Orientation = Orientation.Horizontal, Spacing = 4 };

    void BuildFindBar()
    {
        Button Tool(string glyph, string tip, Action action)
        {
            var button = new Button { Content = new FontIcon { Glyph = glyph, FontSize = 12 }, Padding = new Thickness(8, 7, 8, 7), Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent), BorderThickness = new Thickness(0) };
            ToolTipService.SetToolTip(button, tip);
            button.Click += (_, _) => action();
            return button;
        }
        findBox.PlaceholderText = Loc.T("Web.Find.Placeholder");
        replaceBox.PlaceholderText = Loc.T("Web.Find.ReplacePlaceholder");
        findCount.Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"];
        findBox.TextChanged += (_, _) =>
        {
            view.Find(findBox.Text);
            ShowFindCount();
        };
        findBox.KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Enter) return;
            FindStep(Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down) ? -1 : 1);
            e.Handled = true;
        };
        replaceBox.KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Enter) return;
            ReplaceOne();
            e.Handled = true;
        };
        var findRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        findRow.Children.Add(findBox);
        findRow.Children.Add(findCount);
        findRow.Children.Add(Tool("\uE70E", Loc.T("Mac.Menu.Find.Previous"), () => FindStep(-1)));
        findRow.Children.Add(Tool("\uE70D", Loc.T("Mac.Menu.Find.Next"), () => FindStep(1)));
        findRow.Children.Add(Tool("\uE711", Loc.T("Web.Common.Close"), HideFind));
        var replace = new Button { Content = Loc.T("Web.Find.Replace") };
        replace.Click += (_, _) => ReplaceOne();
        var replaceAll = new Button { Content = Loc.T("Web.Find.ReplaceAll") };
        replaceAll.Click += (_, _) =>
        {
            view.ReplaceAll(findBox.Text, replaceBox.Text);
            ShowFindCount();
        };
        replaceRow.Children.Add(replaceBox);
        replaceRow.Children.Add(replace);
        replaceRow.Children.Add(replaceAll);
        var panel = new StackPanel { Spacing = 6 };
        panel.Children.Add(findRow);
        panel.Children.Add(replaceRow);
        FindHost.Child = panel;
    }

    void ShowFind(bool replacing)
    {
        FindHost.Visibility = Visibility.Visible;
        replaceRow.Visibility = replacing ? Visibility.Visible : Visibility.Collapsed;
        var selected = view.SelectedText;
        if (selected.Length > 0 && !selected.Contains('\n')) findBox.Text = selected;
        view.Find(findBox.Text);
        ShowFindCount();
        findBox.Focus(FocusState.Programmatic);
        findBox.SelectAll();
    }

    void HideFind()
    {
        if (FindHost.Visibility != Visibility.Visible) return;
        FindHost.Visibility = Visibility.Collapsed;
        view.Find("");
        view.FocusEditor();
    }

    void FindStep(int direction)
    {
        if (FindHost.Visibility != Visibility.Visible)
        {
            ShowFind(false);
            return;
        }
        view.SelectMatch(direction);
        ShowFindCount();
    }

    void ReplaceOne()
    {
        if (view.CurrentMatch < 0) view.SelectMatch(1);
        else view.ReplaceMatch(findBox.Text, replaceBox.Text);
        ShowFindCount();
    }

    void ShowFindCount()
    {
        findCount.Text = findBox.Text.Length == 0 ? ""
            : view.MatchCount == 0 ? Loc.T("Web.Find.NoMatches")
            : view.CurrentMatch >= 0 ? Loc.T("Web.Find.Count", view.CurrentMatch + 1, view.MatchCount)
            : Loc.T("Web.Find.Total", view.MatchCount);
    }
}
