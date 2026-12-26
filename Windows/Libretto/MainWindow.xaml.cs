using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Libretto.Engine;
using Libretto.Pages;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Libretto;

public sealed partial class MainWindow : Window
{
    static readonly int[] ZoomLevels = [50, 75, 100, 125, 150, 200, 300];

    readonly EngineClient engine;
    readonly PageView view;
    readonly Inspector inspector;
    internal JsonElement Info;
    string? documentPath;
    string fileName = "";
    bool syncing, prompting, closeConfirmed;

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    static extern uint GetDpiForWindow(IntPtr window);

    public MainWindow(string? openPath)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(DragRegion);
        AppWindow.TitleBar.PreferredHeightOption = Microsoft.UI.Windowing.TitleBarHeightOption.Tall;
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Libretto.ico"));
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(1240 * scale), (int)(820 * scale)));

        var arguments = Environment.GetCommandLineArgs();
        if (arguments.Contains("--dark")) Root.RequestedTheme = ElementTheme.Dark;
        if (arguments.Contains("--light")) Root.RequestedTheme = ElementTheme.Light;

        engine = new EngineClient(DispatcherQueue);
        view = new PageView(engine);
        PageHost.Child = view;
        inspector = new Inspector(this, view);
        InspectorHost.Child = inspector;
        view.SetDark(Root.ActualTheme == ElementTheme.Dark);
        Root.ActualThemeChanged += (_, _) => view.SetDark(Root.ActualTheme == ElementTheme.Dark);

        TitleBarArea.SizeChanged += (_, _) => PlaceTitle();
        TitleStack.SizeChanged += (_, _) => PlaceTitle();
        BuildMenus();
        BuildToolbar();
        BuildFindBar();

        engine.StateChanged += _ => ShowState();
        view.SelectionChanged += ShowSelection;
        view.PagesChanged += ShowStatus;
        view.Edited += () => _ = RefreshInfo();
        view.ZoomChanged += ShowZoom;
        view.MenuRequested += ShowContextMenu;
        view.ShortcutPressed += (key, shift, alt) => Shortcut(key, true, shift, alt);
        view.Failed += message => ShowNotice(message, InfoBarSeverity.Error);
        Root.KeyDown += (_, e) =>
        {
            var control = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
            var shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
            var alt = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
            if (e.Key == VirtualKey.Escape && FindHost.Visibility == Visibility.Visible)
            {
                HideFind();
                e.Handled = true;
            }
            else if (e.OriginalSource is not TextBox && Shortcut(e.Key, control, shift, alt))
            {
                e.Handled = true;
            }
        };
        Root.DragOver += (_, e) =>
        {
            if (e.DataView.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
            {
                e.AcceptedOperation = Windows.ApplicationModel.DataTransfer.DataPackageOperation.Copy;
            }
        };
        Root.Drop += async (_, e) =>
        {
            if (!e.DataView.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems)) return;
            var items = await e.DataView.GetStorageItemsAsync();
            if (items.FirstOrDefault() is Windows.Storage.StorageFile file) await Replacing(() => Open(file.Path));
        };
        AppWindow.Closing += (_, e) =>
        {
            if (closeConfirmed) return;
            e.Cancel = true;
            RequestClose();
        };
        _ = Start(openPath);
    }

    async Task Start(string? openPath)
    {
        var strings = new JsonObject();
        foreach (var (key, value) in Loc.Table) strings[key] = value;
        await engine.Call("init", new JsonObject { ["strings"] = strings, ["locale"] = CultureInfo.CurrentCulture.Name });
        var arguments = Environment.GetCommandLineArgs();
        var pdf = Array.IndexOf(arguments, "--pdf");
        if (pdf > 0)
        {
            if (pdf > 1 && pdf + 1 < arguments.Length && openPath != null && File.Exists(openPath))
            {
                await Open(openPath, converting: true);
                if (documentPath != null && view.HasDocument) await ConvertToPdf(arguments[pdf + 1]);
            }
            Environment.Exit(1);
            return;
        }
        if (openPath != null && File.Exists(openPath)) await Open(openPath);
        if (!view.HasDocument) await NewDocument(false);
        view.FocusEditor();
    }

    // MARK: - Building

    static MenuFlyoutItem Item(string label, Action action, string? shortcut = null)
    {
        var item = new MenuFlyoutItem { Text = label };
        if (shortcut != null) item.KeyboardAcceleratorTextOverride = shortcut;
        item.Click += (_, _) => action();
        return item;
    }

    MenuFlyoutItem Command(string key, string command, string? shortcut = null) => Item(Loc.T(key), () => Run(command), shortcut);

    static string Plain(string label) => label.TrimEnd('…', '.');

    readonly MenuFlyoutSubItem exportItem = new();
    readonly List<MenuFlyoutItemBase> pageOnly = new();
    readonly List<MenuFlyoutItemBase> codeOnly = new();
    MenuBarItem? insertMenu, formatMenu, reviewMenu;
    ToggleMenuFlyoutItem? trackItem, inspectorItem;

    void BuildMenus()
    {
        var file = new MenuBarItem { Title = Loc.T("Mac.Menu.File") };
        file.Items.Add(Command("Mac.Menu.New", "new", "Ctrl+N"));
        file.Items.Add(Command("Web.Menu.NewTextFile", "newText", "Ctrl+Shift+N"));
        file.Items.Add(Command("Mac.Menu.Open", "open", "Ctrl+O"));
        file.Items.Add(recentItem);
        file.Items.Add(new MenuFlyoutSeparator());
        file.Items.Add(Command("Web.Menu.Save", "save", "Ctrl+S"));
        file.Items.Add(Command("Web.Menu.SaveAs", "saveAs", "Ctrl+Shift+S"));
        exportItem.Text = Loc.T("Web.Menu.ExportTo");
        file.Items.Add(exportItem);
        var pdf = Command("Mac.Menu.ExportPDF", "exportPDF");
        var print = Command("Mac.Menu.Print", "print", "Ctrl+P");
        pageOnly.Add(pdf);
        file.Items.Add(pdf);
        file.Items.Add(new MenuFlyoutSeparator());
        file.Items.Add(print);
        file.Items.Add(new MenuFlyoutSeparator());
        file.Items.Add(Command("Mac.Menu.Close", "exit", "Alt+F4"));
        ShowRecents();

        var find = new MenuFlyoutSubItem { Text = Loc.T("Mac.Menu.Find") };
        find.Items.Add(Command("Mac.Menu.Find.Find", "find", "Ctrl+F"));
        find.Items.Add(Command("Mac.Menu.Find.FindReplace", "replace", "Ctrl+H"));
        find.Items.Add(Command("Mac.Menu.Find.Next", "findNext", "F3"));
        find.Items.Add(Command("Mac.Menu.Find.Previous", "findPrevious", "Shift+F3"));
        var goToLine = Command("CodeEditor.GoToLine", "goToLine", "Ctrl+G");
        codeOnly.Add(goToLine);
        var edit = new MenuBarItem { Title = Loc.T("Mac.Menu.Edit") };
        edit.Items.Add(Command("Toolbar.Undo", "undo", "Ctrl+Z"));
        edit.Items.Add(Command("Toolbar.Redo", "redo", "Ctrl+Y"));
        edit.Items.Add(new MenuFlyoutSeparator());
        edit.Items.Add(Command("Toolbar.Cut", "cut", "Ctrl+X"));
        edit.Items.Add(Command("Toolbar.Copy", "copy", "Ctrl+C"));
        edit.Items.Add(Command("Toolbar.Paste", "paste", "Ctrl+V"));
        edit.Items.Add(Command("Mac.Menu.Delete", "delete", "Del"));
        edit.Items.Add(Command("Mac.Menu.SelectAll", "selectAll", "Ctrl+A"));
        edit.Items.Add(new MenuFlyoutSeparator());
        edit.Items.Add(find);
        edit.Items.Add(goToLine);

        insertMenu = new MenuBarItem { Title = Loc.T("ActionBar.Insert") };
        foreach (var item in InsertItems()) insertMenu.Items.Add(item);

        var font = new MenuFlyoutSubItem { Text = Loc.T("Mac.Menu.Font") };
        font.Items.Add(Command("Toolbar.Bold", "bold", "Ctrl+B"));
        font.Items.Add(Command("Toolbar.Italic", "italic", "Ctrl+I"));
        font.Items.Add(Command("Toolbar.Underline", "underline", "Ctrl+U"));
        font.Items.Add(Command("Toolbar.Strikethrough", "strike", "Ctrl+Shift+X"));
        font.Items.Add(new MenuFlyoutSeparator());
        font.Items.Add(Command("Format.Text.Size.Increase", "bigger", "Ctrl+Shift+>"));
        font.Items.Add(Command("Format.Text.Size.Decrease", "smaller", "Ctrl+Shift+<"));
        font.Items.Add(new MenuFlyoutSeparator());
        var baseline = new MenuFlyoutSubItem { Text = Loc.T("Mac.Menu.Baseline") };
        baseline.Items.Add(Command("Mac.Menu.Baseline.Default", "baseline"));
        baseline.Items.Add(Command("Format.Superscript", "superscript", "Ctrl+Shift+="));
        baseline.Items.Add(Command("Format.Subscript", "subscript", "Ctrl+="));
        font.Items.Add(baseline);
        var text = new MenuFlyoutSubItem { Text = Loc.T("Mac.Menu.Text") };
        text.Items.Add(Command("Mac.Menu.AlignLeft", "alignLeft", "Ctrl+L"));
        text.Items.Add(Command("Mac.Menu.AlignCenter", "alignCenter", "Ctrl+E"));
        text.Items.Add(Command("Mac.Menu.AlignJustified", "alignJustified", "Ctrl+J"));
        text.Items.Add(Command("Mac.Menu.AlignRight", "alignRight", "Ctrl+R"));
        var lists = new MenuFlyoutSubItem { Text = Loc.T("Mac.Toolbar.Lists") };
        lists.Items.Add(Command("ActionBar.Bullets", "bullets", "Ctrl+Shift+L"));
        lists.Items.Add(Command("ActionBar.Numbering", "numbering"));
        lists.Items.Add(new MenuFlyoutSeparator());
        lists.Items.Add(Command("Mac.Menu.IncreaseIndent", "indent", "Ctrl+M"));
        lists.Items.Add(Command("Mac.Menu.DecreaseIndent", "outdent", "Ctrl+Shift+M"));
        formatMenu = new MenuBarItem { Title = Loc.T("ActionBar.Format") };
        formatMenu.Items.Add(font);
        formatMenu.Items.Add(text);
        formatMenu.Items.Add(lists);
        formatMenu.Items.Add(new MenuFlyoutSeparator());
        formatMenu.Items.Add(Command("Format.ClearAll", "clearFormatting"));

        reviewMenu = new MenuBarItem { Title = Loc.T("Panel.Review.Title") };
        trackItem = new ToggleMenuFlyoutItem { Text = Loc.T("Review.TrackChanges"), KeyboardAcceleratorTextOverride = "Ctrl+Shift+E" };
        trackItem.Click += (_, _) => Run("trackChanges");
        reviewMenu.Items.Add(trackItem);
        reviewMenu.Items.Add(new MenuFlyoutSeparator());
        reviewMenu.Items.Add(Command("Review.Accept", "acceptChange"));
        reviewMenu.Items.Add(Command("Review.Reject", "rejectChange"));
        reviewMenu.Items.Add(Command("Review.Next", "nextChange"));
        reviewMenu.Items.Add(Command("Review.Previous", "previousChange"));
        reviewMenu.Items.Add(new MenuFlyoutSeparator());
        reviewMenu.Items.Add(Command("Review.AcceptAll", "acceptAll"));
        reviewMenu.Items.Add(Command("Review.RejectAll", "rejectAll"));
        reviewMenu.Items.Add(new MenuFlyoutSeparator());
        reviewMenu.Items.Add(Command("Link.Remove", "removeLink"));
        reviewMenu.Items.Add(new MenuFlyoutSeparator());
        reviewMenu.Items.Add(Command("Toolbar.UnsupportedFeatures.Label", "unsupported"));

        var viewMenu = new MenuBarItem { Title = Loc.T("Mac.Menu.View") };
        inspectorItem = new ToggleMenuFlyoutItem { Text = Loc.T("Mac.Menu.ShowInspector"), IsChecked = true, KeyboardAcceleratorTextOverride = "Ctrl+Alt+I" };
        inspectorItem.Click += (_, _) => Run("toggleInspector");
        viewMenu.Items.Add(inspectorItem);
        viewMenu.Items.Add(new MenuFlyoutSeparator());
        viewMenu.Items.Add(Command("Mac.Menu.ActualSize", "actualSize", "Ctrl+0"));
        viewMenu.Items.Add(Command("Mac.Menu.ZoomIn", "zoomIn", "Ctrl++"));
        viewMenu.Items.Add(Command("Mac.Menu.ZoomOut", "zoomOut", "Ctrl+-"));
        viewMenu.Items.Add(new MenuFlyoutSeparator());
        var appearance = new MenuFlyoutSubItem { Text = Loc.T("Web.Menu.Appearance") };
        foreach (var (key, theme) in new[] { ("Web.Appearance.System", ElementTheme.Default), ("Web.Appearance.Light", ElementTheme.Light), ("Web.Appearance.Dark", ElementTheme.Dark) })
        {
            appearance.Items.Add(Item(Loc.T(key), () => Root.RequestedTheme = theme));
        }
        viewMenu.Items.Add(appearance);

        var help = new MenuBarItem { Title = Loc.T("Mac.Menu.Help") };
        help.Items.Add(Item(Loc.T("Mac.Menu.SourceCode"), () => _ = Launcher.LaunchUriAsync(new Uri("https://github.com/katagaki/Libretto"))));
        help.Items.Add(new MenuFlyoutSeparator());
        help.Items.Add(Item(Loc.T("Mac.Menu.About", "Libretto"), () => _ = ShowAbout()));

        foreach (var item in new[] { file, edit, insertMenu, formatMenu, reviewMenu, viewMenu, help }) Menu.Items.Add(item);
    }

    IEnumerable<MenuFlyoutItemBase> InsertItems()
    {
        yield return Command("Insert.Table", "insertTable");
        yield return Command("Insert.Picture", "insertPicture");
        yield return Command("Insert.PageBreak", "pageBreak", "Ctrl+Enter");
        yield return new MenuFlyoutSeparator();
        yield return Command("Mac.Menu.InsertLink", "link", "Ctrl+K");
        yield return Command("Comments.Add", "addComment", "Ctrl+Alt+M");
    }

    void BuildToolbar()
    {
        foreach (var item in InsertItems()) InsertMenu.Items.Add(item);
        foreach (var (button, key) in new (FrameworkElement, string)[]
        {
            (UndoButton, "Toolbar.Undo"), (RedoButton, "Toolbar.Redo"), (StyleButton, "ActionBar.Style"), (BoldButton, "Toolbar.Bold"),
            (ItalicButton, "Toolbar.Italic"), (UnderlineButton, "Toolbar.Underline"), (StrikeButton, "Toolbar.Strikethrough"),
            (InsertButton, "ActionBar.Insert"), (TrackButton, "Review.TrackChanges"), (UnsupportedButton, "Toolbar.UnsupportedFeatures.Label"),
            (LanguageBox, "Mac.Toolbar.Language"), (InspectorButton, "Mac.Menu.ShowInspector"),
        })
        {
            ToolTipService.SetToolTip(button, Loc.T(key));
        }
        BuildMarkdownTools();
        foreach (var level in ZoomLevels) ZoomBox.Items.Add(new ComboBoxItem { Content = $"{level}%", Tag = level });
        ZoomBox.SelectedIndex = Array.IndexOf(ZoomLevels, 100);
        ZoomBox.SelectionChanged += (_, _) =>
        {
            if (syncing || ZoomBox.SelectedItem is not ComboBoxItem { Tag: int level }) return;
            view.SetZoom(level / 100f);
            view.FocusEditor();
        };
        LanguageBox.SelectionChanged += async (_, _) =>
        {
            if (syncing || LanguageBox.SelectedItem is not ComboBoxItem { Tag: string language }) return;
            await view.Flush();
            await engine.Call("setLanguage", new JsonObject { ["language"] = language });
            await RefreshInfo();
            await view.Refresh();
            view.FocusEditor();
        };
    }

    void OnCommand(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string command }) Run(command);
    }

    // MARK: - Commands

    internal void Run(string command)
    {
        _ = Perform(command);
    }

    static JsonObject Set(string key, JsonNode? value) => new() { [key] = value };

    async Task Perform(string command)
    {
        if (previewing && !PreviewCommands.Contains(command)) await SetMarkdownMode("source");
        var look = view.Current();
        var focus = true;
        switch (command)
        {
            case "undo": await view.Undo(); break;
            case "redo": await view.Redo(); break;
            case "cut": view.Cut(); break;
            case "copy": view.Copy(); break;
            case "paste": await view.Paste(); break;
            case "delete": view.DeleteSelected(); break;
            case "selectAll": view.SelectAll(); break;
            case "bold": await view.Format(Set("b", !(look?.Run.Bold ?? false))); break;
            case "italic": await view.Format(Set("i", !(look?.Run.Italic ?? false))); break;
            case "underline": await view.Format(Set("u", look?.Run.Underline == null)); break;
            case "strike": await view.Format(Set("x", (look?.Run.Strike ?? 0) == 0)); break;
            case "superscript": await view.Format(Set("v", look?.Run.Vertical == "super" ? null : "superscript")); break;
            case "subscript": await view.Format(Set("v", look?.Run.Vertical == "sub" ? null : "subscript")); break;
            case "baseline": await view.Format(Set("v", null)); break;
            case "bigger": await view.Format(Set("zStep", 1)); break;
            case "smaller": await view.Format(Set("zStep", -1)); break;
            case "clearFormatting": await view.Format(Set("clear", true)); break;
            case "alignLeft": await view.SetParagraph(Set("align", "leading")); break;
            case "alignCenter": await view.SetParagraph(Set("align", "center")); break;
            case "alignRight": await view.SetParagraph(Set("align", "trailing")); break;
            case "alignJustified": await view.SetParagraph(Set("align", "justified")); break;
            case "bullets": await view.ToggleList("bulleted"); break;
            case "numbering": await view.ToggleList("numbered"); break;
            case "indent": await view.Indent(1); break;
            case "outdent": await view.Indent(-1); break;
            case "pageBreak": view.InsertPageBreak(); break;
            case "insertTable": await InsertTable(); break;
            case "insertPicture": await InsertPicture(); break;
            case "rowAbove" or "rowBelow" or "columnBefore" or "columnAfter" or "deleteRow" or "deleteColumn" or "headerRow" or "deleteTable":
                await view.TableOperation(command);
                break;
            case "trackChanges":
                var tracking = Info.ValueKind == JsonValueKind.Object && Info.GetProperty("trackRevisions").GetBoolean();
                await view.TrackChanges(!tracking);
                break;
            case "acceptChange": await view.ResolveChange(true); break;
            case "rejectChange": await view.ResolveChange(false); break;
            case "nextChange": view.SelectChange(true); break;
            case "previousChange": view.SelectChange(false); break;
            case "link": await EditLink(); break;
            case "removeLink": await view.RemoveLink(); break;
            case "openLink": await OpenLink(view.LinkAddress); break;
            case "addComment": await AddComment(); break;
            case "print": await Print(); focus = false; break;
            case "exportPDF": await ExportPdf(); break;
            case "acceptAll": await view.AcceptRevisions(true); break;
            case "rejectAll": await view.AcceptRevisions(false); break;
            case "toggleInspector":
                var visible = InspectorHost.Visibility != Visibility.Visible;
                InspectorHost.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
                InspectorButton.IsChecked = visible;
                if (inspectorItem != null) inspectorItem.IsChecked = visible;
                break;
            case "unsupported": await ShowUnsupported(); break;
            case "new": await Replacing(() => NewDocument(false)); break;
            case "newText": await Replacing(() => NewDocument(true)); break;
            case "open": await Replacing(PickAndOpen); break;
            case "save": await Save(false); break;
            case "saveAs": await Save(true); break;
            case "exit": RequestClose(); focus = false; break;
            case "find": ShowFind(false); focus = false; break;
            case "replace": ShowFind(true); focus = false; break;
            case "findNext": FindStep(1); focus = false; break;
            case "findPrevious": FindStep(-1); focus = false; break;
            case "goToLine": await GoToLine(); break;
            case "zoomIn": StepZoom(1); break;
            case "zoomOut": StepZoom(-1); break;
            case "actualSize": view.SetZoom(1); break;
        }
        if (focus) view.FocusEditor();
        ShowSelection();
    }

    bool Shortcut(VirtualKey key, bool control, bool shift, bool alt)
    {
        string? command = null;
        if (control && alt) command = key == VirtualKey.I ? "toggleInspector" : key == VirtualKey.M ? "addComment" : null;
        else if (control)
        {
            command = key switch
            {
                VirtualKey.N => shift ? "newText" : "new",
                VirtualKey.O => "open",
                VirtualKey.S => shift ? "saveAs" : "save",
                VirtualKey.F => "find",
                VirtualKey.H => "replace",
                VirtualKey.G => view.IsCode ? "goToLine" : null,
                VirtualKey.K => "link",
                VirtualKey.P => "print",
                VirtualKey.B => "bold",
                VirtualKey.I => "italic",
                VirtualKey.U => "underline",
                VirtualKey.X when shift => "strike",
                VirtualKey.L => shift ? "bullets" : "alignLeft",
                VirtualKey.E => shift ? "trackChanges" : "alignCenter",
                VirtualKey.R => "alignRight",
                VirtualKey.J => "alignJustified",
                VirtualKey.M => shift ? "outdent" : "indent",
                VirtualKey.Number0 or VirtualKey.NumberPad0 => "actualSize",
                (VirtualKey)187 => shift && view.IsCode ? "zoomIn" : shift ? "superscript" : "zoomIn",
                (VirtualKey)189 or VirtualKey.Subtract => "zoomOut",
                VirtualKey.Add => "zoomIn",
                (VirtualKey)190 when shift => "bigger",
                (VirtualKey)188 when shift => "smaller",
                VirtualKey.Z => shift ? "redo" : "undo",
                VirtualKey.Y => "redo",
                _ => null,
            };
        }
        else if (key == VirtualKey.F3) command = shift ? "findPrevious" : "findNext";
        if (command == null) return false;
        if (view.IsCode && command is "bold" or "italic" or "underline" or "strike" or "alignLeft" or "alignCenter" or "alignRight" or "alignJustified"
            or "bullets" or "indent" or "outdent" or "trackChanges" or "superscript" or "bigger" or "smaller" or "link" or "addComment") return true;
        Run(command);
        return true;
    }

    void StepZoom(int direction)
    {
        var current = (int)Math.Round(view.Zoom * 100);
        var next = direction > 0 ? ZoomLevels.FirstOrDefault(level => level > current, ZoomLevels[^1]) : ZoomLevels.LastOrDefault(level => level < current, ZoomLevels[0]);
        view.SetZoom(next / 100f);
    }

    void ShowZoom(float zoom)
    {
        syncing = true;
        var percent = (int)Math.Round(zoom * 100);
        var index = Array.IndexOf(ZoomLevels, percent);
        ZoomBox.SelectedIndex = index;
        if (index < 0) ZoomBox.PlaceholderText = $"{percent}%";
        syncing = false;
    }

    // MARK: - State

    void PlaceTitle()
    {
        var centred = (TitleBarArea.ActualWidth - TitleStack.ActualWidth) / 2;
        var menusEnd = Menu.TransformToVisual(TitleBarArea).TransformPoint(new Windows.Foundation.Point(Menu.ActualWidth, 0)).X;
        var fits = centred >= menusEnd + 12 && centred + TitleStack.ActualWidth <= TitleBarArea.ActualWidth - 152;
        Grid.SetColumn(TitleStack, fits ? 0 : 2);
        Grid.SetColumnSpan(TitleStack, fits ? 4 : 1);
    }

    void ShowState()
    {
        var state = engine.State;
        UndoButton.IsEnabled = !previewing && (state?.CanUndo ?? false);
        RedoButton.IsEnabled = !previewing && (state?.CanRedo ?? false);
        TitleText.Text = fileName;
        SubtitleText.Text = state?.Edited == true ? "— " + Loc.T("Web.Document.Edited") : "";
        Title = fileName.Length > 0 ? $"{fileName} - Libretto" : "Libretto";
    }

    internal async Task RefreshInfo()
    {
        var result = await engine.Call("info");
        if (!result.Ok) return;
        Info = result.Result;
        fileName = Info.GetProperty("fileName").GetString() ?? "";
        var isText = Info.GetProperty("isText").GetBoolean();
        var page = isText ? Visibility.Collapsed : Visibility.Visible;
        PageTools.Visibility = page;
        PageToolsEnd.Visibility = page;
        LanguageBox.Visibility = isText ? Visibility.Visible : Visibility.Collapsed;
        foreach (var menu in new[] { insertMenu, formatMenu, reviewMenu }) if (menu != null) menu.Visibility = page;
        foreach (var item in codeOnly) item.Visibility = isText ? Visibility.Visible : Visibility.Collapsed;
        ShowReview();
        var tracking = Info.GetProperty("trackRevisions").GetBoolean();
        TrackButton.IsChecked = tracking;
        if (trackItem != null) trackItem.IsChecked = tracking;
        var unsupported = Info.GetProperty("unsupported").GetArrayLength() + Info.GetProperty("drawnDifferently").GetArrayLength();
        UnsupportedButton.Visibility = unsupported > 0 || view.FontChanges.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        syncing = true;
        if (isText && Info.TryGetProperty("languages", out var languages))
        {
            var current = Info.GetProperty("language").GetString();
            if (LanguageBox.Items.Count == 0)
            {
                foreach (var language in languages.EnumerateArray())
                {
                    LanguageBox.Items.Add(new ComboBoxItem { Content = language.GetProperty("name").GetString(), Tag = language.GetProperty("id").GetString() });
                }
            }
            LanguageBox.SelectedItem = LanguageBox.Items.OfType<ComboBoxItem>().FirstOrDefault(item => (string)item.Tag == current);
        }
        syncing = false;

        exportItem.Items.Clear();
        foreach (var format in Info.GetProperty("saveFormats").EnumerateArray())
        {
            var key = format.GetProperty("key").GetString()!;
            exportItem.Items.Add(Item(FormatLabel(key) + "…", () => _ = Export(key)));
        }
        BuildStyleMenu();
        WordsText.Text = isText ? "" : Loc.T("Mobile.WordCount", Info.GetProperty("wordCount").GetInt32());
        inspector.ShowInfo();
        ShowMarkdownMode();
        ShowState();
        ShowSelection();
        ShowStatus();
    }

    internal List<(string Label, string? Choice, string Id)> StyleEntries()
    {
        var entries = new List<(string, string?, string)>();
        if (Info.ValueKind != JsonValueKind.Object) return entries;
        var seen = new HashSet<string>();
        foreach (var choice in Info.GetProperty("styleChoices").EnumerateArray())
        {
            var id = choice.GetProperty("id").GetString() ?? "";
            entries.Add((choice.GetProperty("label").GetString() ?? "", choice.GetProperty("choice").GetString(), id));
            if (id.Length > 0) seen.Add(id);
        }
        foreach (var style in Info.GetProperty("paragraphStyles").EnumerateArray())
        {
            var id = style.GetProperty("id").GetString() ?? "";
            if (seen.Add(id)) entries.Add((style.GetProperty("name").GetString() ?? id, null, id));
        }
        return entries;
    }

    void BuildStyleMenu()
    {
        StyleMenu.Items.Clear();
        foreach (var entry in StyleEntries())
        {
            StyleMenu.Items.Add(Item(entry.Label, () => _ = ApplyStyle(entry.Choice, entry.Id)));
        }
    }

    internal async Task ApplyStyle(string? choice, string id)
    {
        if (choice != null) await view.ApplyStyleChoice(choice);
        else await view.ApplyStyle(id);
        view.FocusEditor();
    }

    void ShowSelection()
    {
        var look = view.Current();
        BoldButton.IsChecked = look?.Run.Bold ?? false;
        ItalicButton.IsChecked = look?.Run.Italic ?? false;
        UnderlineButton.IsChecked = look?.Run.Underline != null;
        StrikeButton.IsChecked = (look?.Run.Strike ?? 0) > 0;
        if (look != null)
        {
            var entries = StyleEntries();
            var styleId = look.StyleId ?? (Info.ValueKind == JsonValueKind.Object ? Info.GetProperty("defaultStyle").GetString() : null);
            var current = entries.FirstOrDefault(entry => entry.Id == styleId);
            StyleName.Text = current.Label ?? Loc.T("ActionBar.Style");
        }
        inspector.ShowSelection(look);
        ShowStatus();
    }

    void ShowStatus()
    {
        if (!view.HasDocument) return;
        if (view.IsCode)
        {
            var (line, column) = view.LineColumn;
            StatusText.Text = Loc.T("Web.Status.LineColumn", line, column);
        }
        else
        {
            StatusText.Text = Loc.T("Web.Status.Page", view.CurrentPage, view.PageCount);
        }
    }

    void ShowNotice(string message, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        if (message.Length == 0) return;
        Notice.Message = message;
        Notice.Severity = severity;
        Notice.IsOpen = true;
    }

    void ShowContextMenu(Windows.Foundation.Point point)
    {
        var menu = new MenuFlyout();
        menu.Items.Add(Command("Toolbar.Cut", "cut", "Ctrl+X"));
        menu.Items.Add(Command("Toolbar.Copy", "copy", "Ctrl+C"));
        menu.Items.Add(Command("Toolbar.Paste", "paste", "Ctrl+V"));
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(Command("Mac.Menu.SelectAll", "selectAll", "Ctrl+A"));
        if (!view.IsCode)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            var style = new MenuFlyoutSubItem { Text = Loc.T("ActionBar.Style") };
            foreach (var entry in StyleEntries()) style.Items.Add(Item(entry.Label, () => _ = ApplyStyle(entry.Choice, entry.Id)));
            menu.Items.Add(style);
            var insert = new MenuFlyoutSubItem { Text = Loc.T("ActionBar.Insert") };
            foreach (var item in InsertItems()) insert.Items.Add(item);
            menu.Items.Add(insert);
            var look = view.Current();
            if (look?.Link == true)
            {
                menu.Items.Add(new MenuFlyoutSeparator());
                if (view.LinkAddress?.StartsWith('#') == true) menu.Items.Add(Command("Bookmarks.Go", "openLink"));
                menu.Items.Add(Item(Loc.T("Mac.Menu.InsertLink"), () => Run("link"), "Ctrl+K"));
                menu.Items.Add(Command("Link.Remove", "removeLink"));
            }
            if (look?.Change == true)
            {
                menu.Items.Add(new MenuFlyoutSeparator());
                menu.Items.Add(Command("Review.Accept", "acceptChange"));
                menu.Items.Add(Command("Review.Reject", "rejectChange"));
            }
            if (view.CurrentCell != null)
            {
                menu.Items.Add(new MenuFlyoutSeparator());
                menu.Items.Add(Command("Table.InsertAbove", "rowAbove"));
                menu.Items.Add(Command("Table.InsertBelow", "rowBelow"));
                menu.Items.Add(Command("Table.InsertLeft", "columnBefore"));
                menu.Items.Add(Command("Table.InsertRight", "columnAfter"));
                menu.Items.Add(new MenuFlyoutSeparator());
                menu.Items.Add(Command("Table.DeleteRow", "deleteRow"));
                menu.Items.Add(Command("Table.DeleteColumn", "deleteColumn"));
                menu.Items.Add(Command("ActionBar.DeleteTable", "deleteTable"));
            }
        }
        menu.ShowAt(view, point);
    }
}
