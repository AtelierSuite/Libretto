using System.Text.Json;
using System.Text.Json.Nodes;
using Libretto.Pages;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Libretto;

/// The panel beside the document: formatting, page setup and review, as the Mac app's inspector has them.
public sealed class Inspector : Grid
{
    static readonly string[] Highlights = ["yellow", "green", "cyan", "magenta", "blue", "red", "darkYellow", "lightGray"];
    static readonly double[] LineSpacings = [1, 1.15, 1.5, 2, 2.5, 3];
    static readonly (string Key, double Width, double Height)[] Papers =
    [
        ("PageSetup.Paper.A4", 595.3, 841.9), ("PageSetup.Paper.Letter", 612, 792), ("PageSetup.Paper.Legal", 612, 1008),
        ("Web.PageSetup.Paper.A5", 419.55, 595.3), ("Web.PageSetup.Paper.B5", 515.9, 728.5),
    ];
    static readonly string[] Swatches =
    [
        "000000", "434343", "666666", "999999", "CCCCCC", "FFFFFF", "C00000", "FF0000", "FFC000", "FFFF00", "92D050", "00B050",
        "00B0F0", "0070C0", "002060", "7030A0", "E36C09", "953734", "17365D", "366092", "4F6128", "5F497A", "31859B", "296BDB",
    ];

    readonly MainWindow window;
    readonly PageView view;
    readonly SelectorBar tabs = new() { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 6, 0, 2) };
    readonly StackPanel format = new() { Spacing = 14 }, page = new() { Spacing = 14 }, review = new() { Spacing = 14 }, code = new() { Spacing = 14 };
    readonly ScrollViewer scroller = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(16, 8, 16, 16) };
    bool syncing, isText;

    readonly ComboBox styleBox = Combo(), fontBox = Combo(), highlightBox = Combo(), lineBox = Combo(), paperBox = Combo(), orientationBox = Combo();
    readonly NumberBox sizeBox = Number(1, 1, 400), beforeBox = Number(2, 0, 400), afterBox = Number(2, 0, 400);
    static readonly string[] PageAlignments = ["top", "center", "bottom", "both"];
    readonly ComboBox pageAlignment = Combo(), cellFormat = Combo();
    readonly TextBlock mirrored = Caption();
    readonly ComboBox numberSection = Combo();
    readonly CheckBox restartNumbers = new() { Content = Loc.T("PageSetup.Restart") };
    readonly NumberBox numberStart = Number(1, 0, 9999);
    readonly Grid numberSectionRow, numberStartRow;
    readonly NumberBox gutterBox = Number(1, 0, 200);
    readonly NumberBox topBox = Number(1, 0, 200), bottomBox = Number(1, 0, 200), leftBox = Number(1, 0, 200), rightBox = Number(1, 0, 200);
    readonly ToggleButton bold, italic, underline, strike, alignLeft, alignCenter, alignRight, alignJustified;
    readonly Border colorSwatch = new() { Width = 22, Height = 14, CornerRadius = new CornerRadius(3), BorderThickness = new Thickness(1) };
    readonly CheckBox keepNext = new(), pageBreakBefore = new();
    readonly ToggleSwitch track = new() { OnContent = "", OffContent = "" };
    readonly StackPanel tableSection = new() { Spacing = 8 }, comments = new() { Spacing = 8 };
    readonly TextBlock languageText = Caption(), encodingText = Caption(), endingsText = Caption();
    readonly TextBox author = new();
    readonly Dictionary<string, Border> commentCards = new();
    List<(string Label, string? Choice, string Id)> styles = new();

    public Inspector(MainWindow window, PageView view)
    {
        this.window = window;
        this.view = view;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition());
        Children.Add(tabs);
        SetRow(scroller, 1);
        Children.Add(scroller);
        foreach (var key in new[] { "ActionBar.Format", "ActionBar.PageSetup", "Panel.Review.Title" }) tabs.Items.Add(new SelectorBarItem { Text = Loc.T(key) });
        tabs.SelectedItem = tabs.Items[0];
        tabs.SelectionChanged += (_, _) => ShowPane();

        bold = Toggle("\uE8DD", "Toolbar.Bold", "bold");
        italic = Toggle("\uE8DB", "Toolbar.Italic", "italic");
        underline = Toggle("\uE8DC", "Toolbar.Underline", "underline");
        strike = Toggle("\uEDE0", "Toolbar.Strikethrough", "strike");
        alignLeft = Toggle("\uE8E4", "Mac.Menu.AlignLeft", "alignLeft");
        alignCenter = Toggle("\uE8E3", "Mac.Menu.AlignCenter", "alignCenter");
        alignRight = Toggle("\uE8E2", "Mac.Menu.AlignRight", "alignRight");
        alignJustified = Toggle(Icons.Justify, "Mac.Menu.AlignJustified", "alignJustified");
        numberSectionRow = Row(Loc.T("PageSetup.Section"), numberSection);
        numberStartRow = Row(Loc.T("PageSetup.FirstNumber"), numberStart);
        BuildFormat();
        BuildPage();
        BuildReview();
        BuildCode();
        ShowPane();
    }

    // MARK: - Pieces

    static ComboBox Combo() => new() { HorizontalAlignment = HorizontalAlignment.Stretch };

    static NumberBox Number(double step, double minimum, double maximum) => new()
    {
        SmallChange = step, LargeChange = step, Minimum = minimum, Maximum = maximum, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
        HorizontalAlignment = HorizontalAlignment.Stretch,
    };

    static TextBlock Caption() => new() { Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };

    static StackPanel Section(string title, params UIElement[] rows)
    {
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new TextBlock { Text = title, Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] });
        foreach (var row in rows) panel.Children.Add(row);
        return panel;
    }

    static Grid Row(string label, FrameworkElement control)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(92) });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        var text = Caption();
        text.Text = label;
        grid.Children.Add(text);
        SetColumn(control, 1);
        grid.Children.Add(control);
        return grid;
    }

    static StackPanel Line(params UIElement[] items)
    {
        var panel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        foreach (var item in items) panel.Children.Add(item);
        return panel;
    }

    ToggleButton Toggle(string icon, string tip, string command)
    {
        var button = new ToggleButton { Content = Icons.Element(icon, 15), Width = 40, Height = 32, Padding = new Thickness(0) };
        ToolTipService.SetToolTip(button, Loc.T(tip));
        button.Click += (_, _) => window.Run(command);
        return button;
    }

    Button Tool(string icon, string tip, string command)
    {
        var button = new Button { Content = Icons.Element(icon, 15), Width = 40, Height = 32, Padding = new Thickness(0) };
        ToolTipService.SetToolTip(button, Loc.T(tip));
        button.Click += (_, _) => window.Run(command);
        return button;
    }

    Button Wide(string key, string command)
    {
        var button = new Button { Content = Loc.T(key).TrimEnd('…'), HorizontalAlignment = HorizontalAlignment.Stretch };
        button.Click += (_, _) => window.Run(command);
        return button;
    }

    static Grid Pair(FrameworkElement first, FrameworkElement second)
    {
        var grid = new Grid { ColumnSpacing = 6 };
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.Children.Add(first);
        SetColumn(second, 1);
        grid.Children.Add(second);
        return grid;
    }

    async void Apply(Func<Task> change)
    {
        if (syncing) return;
        await change();
        view.FocusEditor();
    }

    static JsonObject Set(string key, JsonNode? value) => new() { [key] = value };

    // MARK: - Panes

    void BuildFormat()
    {
        styleBox.SelectionChanged += (_, _) =>
        {
            if (syncing || styleBox.SelectedIndex < 0 || styleBox.SelectedIndex >= styles.Count) return;
            var entry = styles[styleBox.SelectedIndex];
            _ = window.ApplyStyle(entry.Choice, entry.Id);
        };
        fontBox.SelectionChanged += (_, _) => Apply(() => view.Format(Set("f", fontBox.SelectedIndex <= 0 ? null : fontBox.SelectedItem as string)));
        sizeBox.ValueChanged += (_, e) =>
        {
            if (!double.IsNaN(e.NewValue)) Apply(() => view.Format(Set("z", e.NewValue)));
        };
        highlightBox.Items.Add(Loc.T("Highlight.None"));
        foreach (var name in Highlights) highlightBox.Items.Add(Loc.T($"Highlight.{name}"));
        highlightBox.SelectionChanged += (_, _) => Apply(() => view.Format(Set("hl", highlightBox.SelectedIndex <= 0 ? null : Highlights[highlightBox.SelectedIndex - 1])));

        var palette = new VariableSizedWrapGrid { Orientation = Orientation.Horizontal, MaximumRowsOrColumns = 6, ItemWidth = 30, ItemHeight = 30 };
        var flyout = new Flyout { Content = palette };
        foreach (var hex in Swatches)
        {
            var swatch = new Button
            {
                Width = 26, Height = 26, Padding = new Thickness(0), CornerRadius = new CornerRadius(4),
                Background = new SolidColorBrush(Tone.Hex(hex)), BorderBrush = new SolidColorBrush(Color.FromArgb(60, 128, 128, 128)),
            };
            swatch.Resources["ButtonBackgroundPointerOver"] = swatch.Background;
            swatch.Resources["ButtonBackgroundPressed"] = swatch.Background;
            swatch.Click += (_, _) =>
            {
                flyout.Hide();
                Apply(() => view.Format(Set("c", hex)));
            };
            palette.Children.Add(swatch);
        }
        colorSwatch.BorderBrush = new SolidColorBrush(Color.FromArgb(90, 128, 128, 128));
        var color = new DropDownButton { Content = colorSwatch, Flyout = flyout, HorizontalAlignment = HorizontalAlignment.Left };

        lineBox.SelectionChanged += (_, _) =>
        {
            if (lineBox.SelectedIndex >= 0 && lineBox.SelectedIndex < LineSpacings.Length) Apply(() => view.SetParagraph(Set("line", LineSpacings[lineBox.SelectedIndex])));
        };
        foreach (var value in LineSpacings) lineBox.Items.Add(value.ToString("0.##"));
        beforeBox.ValueChanged += (_, e) =>
        {
            if (!double.IsNaN(e.NewValue)) Apply(() => view.SetParagraph(Set("before", e.NewValue)));
        };
        afterBox.ValueChanged += (_, e) =>
        {
            if (!double.IsNaN(e.NewValue)) Apply(() => view.SetParagraph(Set("after", e.NewValue)));
        };
        keepNext.Content = Loc.T("Paragraph.KeepWithNext");
        pageBreakBefore.Content = Loc.T("Paragraph.PageBreakBefore");
        keepNext.Click += (_, _) => Apply(() => view.SetParagraph(Set("keepNext", keepNext.IsChecked == true)));
        pageBreakBefore.Click += (_, _) => Apply(() => view.SetParagraph(Set("pageBreakBefore", pageBreakBefore.IsChecked == true)));

        tableSection.Children.Add(new TextBlock { Text = Loc.T("Panel.Table.Title"), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] });
        cellFormat.PlaceholderText = Loc.T("Cells.Title");
        cellFormat.SelectionChanged += (_, _) =>
        {
            if (syncing || cellFormat.SelectedItem is not ComboBoxItem { Tag: string operation }) return;
            cellFormat.SelectedIndex = -1;
            Apply(() => view.TableOperation(operation));
        };
        tableSection.Children.Add(cellFormat);
        tableSection.Children.Add(Pair(Wide("Table.InsertAbove", "rowAbove"), Wide("Table.InsertBelow", "rowBelow")));
        tableSection.Children.Add(Pair(Wide("Table.InsertLeft", "columnBefore"), Wide("Table.InsertRight", "columnAfter")));
        tableSection.Children.Add(Pair(Wide("Table.DeleteRow", "deleteRow"), Wide("Table.DeleteColumn", "deleteColumn")));
        tableSection.Children.Add(Pair(Wide("Table.Look.HeaderRow", "headerRow"), Wide("ActionBar.DeleteTable", "deleteTable")));

        format.Children.Add(Section(Loc.T("ActionBar.Style"), styleBox));
        format.Children.Add(Section(Loc.T("Format.Section.Text"),
            Row(Loc.T("Format.Font"), fontBox),
            Row(Loc.T("Format.Text.Size"), sizeBox),
            Line(bold, italic, underline, strike),
            Row(Loc.T("Mac.Format.Colour"), color),
            Row(Loc.T("Format.Section.Highlight"), highlightBox),
            Wide("Format.ClearAll", "clearFormatting")));
        format.Children.Add(Section(Loc.T("ActionBar.Paragraph"),
            Line(alignLeft, alignCenter, alignRight, alignJustified),
            Line(
                Tool("\uE8FD", "ActionBar.Bullets", "bullets"), Tool("\uE9D5", "ActionBar.Numbering", "numbering"),
                Tool("\uE291", "Mac.Menu.DecreaseIndent", "outdent"), Tool("\uE290", "Mac.Menu.IncreaseIndent", "indent")),
            Row(Loc.T("Mac.Format.SpacingBefore"), beforeBox),
            Row(Loc.T("Mac.Format.SpacingAfter"), afterBox),
            Row(Loc.T("Paragraph.LineSpacing"), lineBox),
            keepNext, pageBreakBefore));
        format.Children.Add(tableSection);
    }

    void BuildPage()
    {
        foreach (var key in new[] { "PageSetup.Top", "Alignment.Center", "PageSetup.Bottom", "Alignment.Justified" })
            pageAlignment.Items.Add(Loc.T(key));
        pageAlignment.SelectionChanged += (_, _) =>
        {
            var index = pageAlignment.SelectedIndex;
            if (!syncing && index >= 0) Apply(() => view.PageSetup(new JsonObject { ["vertical"] = PageAlignments[index] }));
        };
        orientationBox.Items.Add(Loc.T("PageSetup.Portrait"));
        orientationBox.Items.Add(Loc.T("PageSetup.Landscape"));
        paperBox.SelectionChanged += (_, _) =>
        {
            if (syncing || paperBox.SelectedIndex < 0 || paperBox.SelectedIndex >= Papers.Length) return;
            var paper = Papers[paperBox.SelectedIndex];
            var landscape = orientationBox.SelectedIndex == 1;
            Apply(() => view.PageSetup(new JsonObject { ["width"] = landscape ? paper.Height : paper.Width, ["height"] = landscape ? paper.Width : paper.Height }));
        };
        orientationBox.SelectionChanged += (_, _) =>
        {
            if (syncing || window.Info.ValueKind != JsonValueKind.Object) return;
            var setup = window.Info.GetProperty("pageSetup");
            var width = setup.GetProperty("width").GetDouble();
            var height = setup.GetProperty("height").GetDouble();
            var landscape = orientationBox.SelectedIndex == 1;
            if (landscape == width > height) return;
            Apply(() => view.PageSetup(new JsonObject { ["width"] = height, ["height"] = width }));
        };
        foreach (var (box, key) in new[] { (topBox, "top"), (bottomBox, "bottom"), (leftBox, "left"), (rightBox, "right"), (gutterBox, "gutter") })
        {
            box.ValueChanged += (_, e) =>
            {
                if (!double.IsNaN(e.NewValue)) Apply(() => view.PageSetup(Set(key, e.NewValue / 25.4 * 72)));
            };
        }
        page.Children.Add(Section(Loc.T("PageSetup.Section.Paper"), Row(Loc.T("PageSetup.Paper"), paperBox), Row(Loc.T("PageSetup.Orientation"), orientationBox),
            Row(Loc.T("PageSetup.Vertical"), pageAlignment)));
        page.Children.Add(Section(Loc.T("PageSetup.Section.Margins") + " (mm)",
            Row(Loc.T("Mac.Page.Top"), topBox), Row(Loc.T("Mac.Page.Bottom"), bottomBox), Row(Loc.T("Mac.Page.Left"), leftBox), Row(Loc.T("Mac.Page.Right"), rightBox),
            Row(Loc.T("PageSetup.Gutter"), gutterBox), mirrored));
        numberSection.SelectionChanged += (_, _) =>
        {
            if (!syncing) ShowNumbering(window.Info.GetProperty("pageSetup").GetProperty("numberStarts"));
        };
        restartNumbers.Click += (_, _) => ChangeNumbering(restartNumbers.IsChecked == true ? 1 : null);
        numberStart.ValueChanged += (_, e) =>
        {
            if (!syncing && double.IsFinite(e.NewValue)) ChangeNumbering((int)Math.Round(e.NewValue));
        };
        page.Children.Add(Section(Loc.T("PageSetup.Numbering"), numberSectionRow, restartNumbers, numberStartRow));
    }

    void ChangeNumbering(int? value)
    {
        int section = numberSection.SelectedIndex;
        if (section >= 0) Apply(() => view.PageSetup(new JsonObject { ["numberSection"] = section, ["numberStart"] = value }));
    }

    void ShowNumbering(JsonElement starts)
    {
        var wasSyncing = syncing;
        syncing = true;
        int count = starts.GetArrayLength();
        int index = Math.Clamp(numberSection.SelectedIndex, 0, count - 1);
        if (numberSection.Items.Count != count)
        {
            numberSection.Items.Clear();
            for (int i = 1; i <= count; i++) numberSection.Items.Add(i.ToString());
        }
        numberSection.SelectedIndex = index;
        numberSectionRow.Visibility = count > 1 ? Visibility.Visible : Visibility.Collapsed;
        bool restart = starts[index].ValueKind == JsonValueKind.Number;
        restartNumbers.IsChecked = restart;
        numberStart.Value = restart ? starts[index].GetInt32() : 1;
        numberStartRow.Visibility = restart ? Visibility.Visible : Visibility.Collapsed;
        syncing = wasSyncing;
    }

    readonly StackPanel formFields = new() { Spacing = 8 };

    void ShowFormFields(JsonElement info)
    {
        formFields.Children.Clear();
        if (info.TryGetProperty("protection", out var protection) && protection.GetString() is { Length: > 0 } label)
        {
            formFields.Children.Add(new TextBlock { Text = label, TextWrapping = TextWrapping.Wrap });
            if (info.GetProperty("protectionAction").GetString() is { Length: > 0 } action)
            {
                var stop = new Button { Content = action };
                stop.Click += async (_, _) => await view.StopProtection();
                formFields.Children.Add(stop);
            }
        }
        var updateFields = new Button { Content = Loc.T("Fields.Refresh"), IsEnabled = string.IsNullOrEmpty(protection.GetString()) };
        updateFields.Click += async (_, _) => await view.UpdateFields();
        formFields.Children.Add(updateFields);
        if (info.TryGetProperty("structure", out var changes))
        {
            foreach (var change in changes.EnumerateArray())
            {
                var key = change.GetProperty("id").GetString() ?? "";
                var accept = new Button { Content = Loc.T("Structure.Accept"), IsEnabled = string.IsNullOrEmpty(protection.GetString()) };
                var reject = new Button { Content = Loc.T("Structure.Reject"), IsEnabled = accept.IsEnabled };
                accept.Click += async (_, _) => await view.ResolveStructure(key, true);
                reject.Click += async (_, _) => await view.ResolveStructure(key, false);
                formFields.Children.Add(Section(change.GetProperty("label").GetString() ?? "", Line(accept, reject)));
            }
        }
        if (info.TryGetProperty("bookmarks", out var bookmarks))
        {
            var editable = string.IsNullOrEmpty(protection.GetString());
            var names = Combo();
            var input = new TextBox { PlaceholderText = Loc.T("Bookmarks.Title") };
            var panel = Section(Loc.T("Bookmarks.Title"));
            foreach (var mark in bookmarks.EnumerateArray()) names.Items.Add(mark.GetProperty("name").GetString() ?? "");
            var go = new Button { Content = Loc.T("Bookmarks.Go"), IsEnabled = false };
            var reference = new Button { Content = Loc.T("Bookmarks.Reference"), IsEnabled = false };
            if (names.Items.Count > 0)
            {
                panel.Children.Add(names);
                panel.Children.Add(go);
            }
            var add = new Button { Content = Loc.T("Bookmarks.Add") };
            var rename = new Button { Content = Loc.T("Bookmarks.Rename"), IsEnabled = false };
            var delete = new Button { Content = Loc.T("Bookmarks.Delete"), IsEnabled = false };
            var link = new Button { Content = Loc.T("Bookmarks.Link"), IsEnabled = false };
            if (editable)
            {
                panel.Children.Add(input);
                panel.Children.Add(add);
                if (names.Items.Count > 0)
                {
                    panel.Children.Add(Line(rename, delete));
                    panel.Children.Add(link);
                    panel.Children.Add(reference);
                }
            }
            names.SelectionChanged += (_, _) =>
            {
                if (names.SelectedIndex < 0) return;
                input.Text = names.SelectedItem as string ?? "";
                go.IsEnabled = reference.IsEnabled = rename.IsEnabled = delete.IsEnabled = link.IsEnabled = true;
            };
            go.Click += (_, _) =>
            {
                if (names.SelectedIndex < 0) return;
                var mark = bookmarks[names.SelectedIndex];
                view.GoToBookmark(mark.GetProperty("p").GetString() ?? "", mark.GetProperty("o").GetInt32());
            };
            reference.Click += async (_, _) => await view.Bookmark("reference", names.SelectedItem as string ?? "");
            add.Click += async (_, _) => await view.Bookmark("add", input.Text.Trim());
            rename.Click += async (_, _) => await view.Bookmark("rename", names.SelectedItem as string ?? "", input.Text.Trim());
            delete.Click += async (_, _) => await view.Bookmark("delete", names.SelectedItem as string ?? "");
            link.Click += async (_, _) =>
            {
                var selected = view.LinkContext().Text;
                if (names.SelectedItem is string name) await view.SetLink("#" + name, selected.Length == 0 ? name : selected);
            };
            if (panel.Children.Count > 1) formFields.Children.Add(panel);
        }
        if (!info.TryGetProperty("forms", out var forms) || forms.GetArrayLength() == 0) return;
        var controls = new StackPanel { Spacing = 8 };
        string heading = "";
        foreach (var field in forms.EnumerateArray())
        {
            string Read(string name) => field.GetProperty(name).GetString() ?? "";
            var id = Read("id");
            var titleKey = id.StartsWith("margin/", StringComparison.Ordinal) ? "Margins.Title"
                : id.StartsWith("box/", StringComparison.Ordinal) ? "TextBoxes.Title"
                : id.StartsWith("embedded/", StringComparison.Ordinal) ? "Embedded.Title"
                : id.StartsWith("picture/", StringComparison.Ordinal) ? "Pictures.Title"
                : id.StartsWith("property/", StringComparison.Ordinal) ? "Properties.Title" : "Forms.Title";
            if (titleKey != heading)
            {
                heading = titleKey;
                controls = new StackPanel { Spacing = 8 };
                formFields.Children.Add(Section(Loc.T(heading), controls));
            }
            var value = Read("value");
            var title = Read("title");
            var kind = Read("kind");
            Control input;
            if (kind == "picture")
            {
                var button = new Button { Content = title };
                button.Click += async (_, _) => await window.InsertPicture(id);
                input = button;
            }
            else if (kind == "checkbox")
            {
                var check = new CheckBox { Content = title, IsChecked = value == "1" };
                check.Click += async (_, _) => await view.FillForm(id, check.IsChecked == true ? "1" : "0");
                input = check;
            }
            else if (kind is "list" or "combo")
            {
                var combo = new ComboBox { Header = title, IsEditable = kind == "combo", HorizontalAlignment = HorizontalAlignment.Stretch };
                foreach (var entry in field.GetProperty("options").EnumerateArray()) combo.Items.Add(entry.GetString() ?? "");
                combo.SelectedItem = value;
                if (combo.IsEditable) combo.Text = value;
                combo.SelectionChanged += async (_, _) =>
                {
                    if (!syncing && combo.SelectedItem is string choice && choice != value) await view.FillForm(id, choice);
                };
                combo.TextSubmitted += async (_, e) => { e.Handled = true; await view.FillForm(id, e.Text); };
                input = combo;
            }
            else if (kind == "date")
            {
                var date = new CalendarDatePicker { Header = title, HorizontalAlignment = HorizontalAlignment.Stretch };
                if (DateTimeOffset.TryParseExact(value, "yyyy-MM-dd", System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.None, out var current)) date.Date = current;
                date.DateChanged += async (_, e) =>
                {
                    if (!syncing && e.NewDate is { } selected) await view.FillForm(id, selected.ToString("yyyy-MM-dd", System.Globalization.CultureInfo.InvariantCulture));
                };
                input = date;
            }
            else
            {
                var text = new TextBox { Header = title, Text = value, MaxLength = field.GetProperty("limit").GetInt32() };
                text.LostFocus += async (_, _) =>
                {
                    if (!syncing && text.Text != value) await view.FillForm(id, text.Text);
                };
                input = text;
            }
            input.IsEnabled = !field.GetProperty("locked").GetBoolean();
            controls.Children.Add(input);
        }
    }

    void BuildReview()
    {
        track.Toggled += (_, _) =>
        {
            if (!syncing) window.Run("trackChanges");
        };
        author.PlaceholderText = Loc.T("Comment.DefaultAuthor");
        author.Text = window.AuthorName;
        author.LostFocus += (_, _) => window.AuthorName = author.Text;
        review.Children.Add(formFields);
        review.Children.Add(Section(Loc.T("Review.Section.Changes"),
            Row(Loc.T("Review.TrackChanges"), track),
            Pair(Wide("Review.Accept", "acceptChange"), Wide("Review.Reject", "rejectChange")),
            Pair(Wide("Review.Previous", "previousChange"), Wide("Review.Next", "nextChange")),
            Wide("Review.AcceptAll", "acceptAll"), Wide("Review.RejectAll", "rejectAll"),
            Row(Loc.T("Comments.YourName"), author)));
        review.Children.Add(Section(Loc.T("Panel.Comments.Title"), Wide("Comments.Add", "addComment"), comments));
    }

    void BuildCode()
    {
        code.Children.Add(Section(Loc.T("CodeEditor.TextFile"),
            Row(Loc.T("Mac.Toolbar.Language"), languageText), Row(Loc.T("Mac.CodeEditor.Encoding"), encodingText), Row(Loc.T("Mac.CodeEditor.LineEndings"), endingsText)));
    }

    void ShowPane()
    {
        tabs.Visibility = isText ? Visibility.Collapsed : Visibility.Visible;
        var index = tabs.Items.IndexOf(tabs.SelectedItem);
        scroller.Content = isText ? code : index switch { 1 => page, 2 => review, _ => format };
    }

    // MARK: - Showing

    public void ShowInfo()
    {
        var info = window.Info;
        if (info.ValueKind != JsonValueKind.Object) return;
        syncing = true;
        isText = info.GetProperty("isText").GetBoolean();
        ShowPane();
        if (isText)
        {
            var language = info.GetProperty("language").GetString();
            languageText.Text = info.GetProperty("languages").EnumerateArray()
                .FirstOrDefault(entry => entry.GetProperty("id").GetString() == language) is { ValueKind: JsonValueKind.Object } found
                ? found.GetProperty("name").GetString() ?? "" : "";
            encodingText.Text = info.GetProperty("encoding").GetString() ?? "";
            endingsText.Text = (info.GetProperty("lineEnding").GetString() ?? "").ToUpperInvariant();
            syncing = false;
            return;
        }
        cellFormat.IsEnabled = string.IsNullOrEmpty(info.GetProperty("protection").GetString());
        if (cellFormat.Items.Count == 0 && info.TryGetProperty("cellFormats", out var formats))
            foreach (var format in formats.EnumerateArray())
                cellFormat.Items.Add(new ComboBoxItem { Content = format.GetProperty("label").GetString(), Tag = format.GetProperty("op").GetString() });
        styles = window.StyleEntries();
        styleBox.Items.Clear();
        foreach (var entry in styles) styleBox.Items.Add(entry.Label);

        var families = info.GetProperty("fonts").EnumerateArray().Select(font => font.GetString() ?? "").Where(name => name.Length > 0 && !name.StartsWith('+'))
            .Concat(Fonts.Installed).Distinct(StringComparer.OrdinalIgnoreCase).OrderBy(name => name, StringComparer.CurrentCultureIgnoreCase).ToList();
        if (fontBox.Items.Count != families.Count + 1)
        {
            fontBox.Items.Clear();
            fontBox.Items.Add(Loc.T("Mac.Format.SystemFont"));
            foreach (var family in families) fontBox.Items.Add(family);
        }

        var setup = info.GetProperty("pageSetup");
        ShowNumbering(setup.GetProperty("numberStarts"));
        pageAlignment.SelectedIndex = Array.IndexOf(PageAlignments, setup.GetProperty("vertical").GetString());
        mirrored.Text = Loc.T("PageSetup.Mirrored");
        mirrored.Visibility = setup.GetProperty("mirror").GetBoolean() ? Visibility.Visible : Visibility.Collapsed;
        var width = setup.GetProperty("width").GetDouble();
        var height = setup.GetProperty("height").GetDouble();
        var shorter = Math.Min(width, height);
        var longer = Math.Max(width, height);
        paperBox.Items.Clear();
        foreach (var paper in Papers) paperBox.Items.Add(Loc.T(paper.Key));
        var known = Array.FindIndex(Papers, paper => Math.Abs(paper.Width - shorter) < 2 && Math.Abs(paper.Height - longer) < 2);
        if (known < 0)
        {
            paperBox.Items.Add($"{Math.Round(shorter / 72 * 25.4)} × {Math.Round(longer / 72 * 25.4)} mm");
            known = Papers.Length;
        }
        paperBox.SelectedIndex = known;
        orientationBox.SelectedIndex = width > height ? 1 : 0;
        foreach (var (box, key) in new[] { (topBox, "top"), (bottomBox, "bottom"), (leftBox, "left"), (rightBox, "right"), (gutterBox, "gutter") })
        {
            box.Value = Math.Round(setup.GetProperty(key).GetDouble() / 72 * 25.4 * 10) / 10;
        }

        ShowFormFields(info);
        track.IsEnabled = !info.TryGetProperty("protection", out var restriction) || string.IsNullOrEmpty(restriction.GetString());
        track.IsOn = info.GetProperty("trackRevisions").GetBoolean();
        comments.Children.Clear();
        commentCards.Clear();
        foreach (var comment in info.GetProperty("comments").EnumerateArray())
        {
            var id = comment.GetProperty("id").GetString() ?? "";
            var card = CommentCard(comment, id);
            commentCards[id] = card;
            comments.Children.Add(card);
        }
        ShowSelectedComments();
        if (comments.Children.Count == 0)
        {
            var none = Caption();
            none.Text = Loc.T("Comments.None");
            none.Opacity = 0.6;
            comments.Children.Add(none);
        }
        syncing = false;
    }

    Border CommentCard(JsonElement comment, string id)
    {
        var done = comment.GetProperty("done").GetBoolean();
        var isReply = comment.TryGetProperty("reply", out _);
        var text = comment.GetProperty("text").GetString() ?? "";
        var panel = new StackPanel { Spacing = 3 };
        var heading = new Grid { ColumnSpacing = 6 };
        heading.ColumnDefinitions.Add(new ColumnDefinition());
        heading.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        heading.Children.Add(new TextBlock
        {
            Text = comment.GetProperty("author").GetString(), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"],
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        if (DateTimeOffset.TryParse(comment.GetProperty("date").GetString(), out var date))
        {
            var when = Caption();
            when.Text = date.LocalDateTime.ToString("g");
            when.Opacity = 0.6;
            SetColumn(when, 1);
            heading.Children.Add(when);
        }
        panel.Children.Add(heading);
        if (!isReply && comment.TryGetProperty("quote", out var quote) && quote.GetString() is { Length: > 0 } quoted)
        {
            var line = Caption();
            line.Text = quoted;
            line.Opacity = 0.6;
            line.MaxLines = 2;
            line.TextTrimming = TextTrimming.CharacterEllipsis;
            line.FontStyle = Windows.UI.Text.FontStyle.Italic;
            panel.Children.Add(line);
        }
        panel.Children.Add(new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, Opacity = done ? 0.6 : 1 });
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Margin = new Thickness(0, 2, 0, 0) };
        actions.Children.Add(Link(done ? "Comments.Reopen" : "Comments.Resolve", () => window.ResolveComment(id, !done)));
        actions.Children.Add(Link("Comments.Reply", () => window.ReplyToComment(id)));
        actions.Children.Add(Link("Comments.Edit", () => window.EditComment(id, text)));
        actions.Children.Add(Link("Comments.Delete", () => window.DeleteComment(id)));
        panel.Children.Add(actions);
        var card = new Border
        {
            Child = panel, Padding = new Thickness(10, 8, 10, 8), CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(1),
            Margin = new Thickness(isReply ? 14 : 0, 0, 0, 0), Background = new SolidColorBrush(Color.FromArgb(20, 128, 128, 128)),
            BorderBrush = CardEdge,
        };
        card.Tapped += (_, _) => window.SelectComment(id);
        return card;
    }

    static readonly SolidColorBrush CardEdge = new(Color.FromArgb(70, 128, 128, 128)), CardSelected = new(Color.FromArgb(255, 0x29, 0x6B, 0xDB));

    static HyperlinkButton Link(string key, Func<Task> action)
    {
        var button = new HyperlinkButton { Content = Loc.T(key), Padding = new Thickness(0), FontSize = 12, MinHeight = 0 };
        button.Click += (_, _) => _ = action();
        return button;
    }

    /// Marks the cards of the comments on the selected text.
    void ShowSelectedComments()
    {
        var selected = window.SelectedComments();
        foreach (var (id, card) in commentCards)
        {
            card.BorderBrush = selected.Contains(id) ? CardSelected : CardEdge;
        }
    }

    public void ShowReviewTab()
    {
        if (isText) return;
        tabs.SelectedItem = tabs.Items[2];
    }

    public void ShowSelection(PageView.Appearance? look)
    {
        if (look == null || isText) return;
        ShowSelectedComments();
        syncing = true;
        var info = window.Info;
        var styleId = look.StyleId ?? (info.ValueKind == JsonValueKind.Object ? info.GetProperty("defaultStyle").GetString() : null);
        styleBox.SelectedIndex = styles.FindIndex(entry => entry.Id == styleId);
        var family = look.Run.Stack?.Split(',')[0].Trim().Trim('"');
        var fontIndex = family == null ? 0 : fontBox.Items.IndexOf(fontBox.Items.OfType<string>().FirstOrDefault(name => string.Equals(name, family, StringComparison.OrdinalIgnoreCase)));
        fontBox.SelectedIndex = Math.Max(0, fontIndex);
        sizeBox.Value = look.Run.Size;
        bold.IsChecked = look.Run.Bold;
        italic.IsChecked = look.Run.Italic;
        underline.IsChecked = look.Run.Underline != null;
        strike.IsChecked = look.Run.Strike > 0;
        colorSwatch.Background = new SolidColorBrush(look.Run.Color?.Light ?? Color.FromArgb(255, 0, 0, 0));
        highlightBox.SelectedIndex = look.Run.Highlight is { } highlight ? Math.Max(0, Array.FindIndex(Highlights, name => HighlightColors.TryGetValue(name, out var color) && color == highlight.Light) + 1) : 0;
        alignLeft.IsChecked = look.Paragraph.Align == "left";
        alignCenter.IsChecked = look.Paragraph.Align == "center";
        alignRight.IsChecked = look.Paragraph.Align == "right";
        alignJustified.IsChecked = look.Paragraph.Align == "justify";
        beforeBox.Value = look.Paragraph.Before;
        afterBox.Value = look.Paragraph.After;
        lineBox.SelectedIndex = Array.FindIndex(LineSpacings, value => Math.Abs(value - (look.Paragraph.LineMultiple ?? 1)) < 0.01);
        keepNext.IsChecked = look.KeepNext;
        pageBreakBefore.IsChecked = look.PageBreakBefore;
        tableSection.Visibility = look.InTable ? Visibility.Visible : Visibility.Collapsed;
        syncing = false;
    }

    static readonly Dictionary<string, Color> HighlightColors = new()
    {
        ["yellow"] = Tone.Hex("FFFF00"), ["green"] = Tone.Hex("00FF00"), ["cyan"] = Tone.Hex("00FFFF"), ["magenta"] = Tone.Hex("FF00FF"),
        ["blue"] = Tone.Hex("0000FF"), ["red"] = Tone.Hex("FF0000"), ["darkYellow"] = Tone.Hex("808000"), ["lightGray"] = Tone.Hex("C0C0C0"),
    };
}
