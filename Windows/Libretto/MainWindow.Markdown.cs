using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Windows.System;

namespace Libretto;

/// A Markdown file shown as its source, as it reads, or as rich text to edit.
public sealed partial class MainWindow
{
    static readonly HashSet<string> PreviewCommands =
        ["new", "newText", "open", "save", "saveAs", "print", "exit", "toggleInspector", "unsupported"];

    bool previewing;
    bool previewReady;

    bool IsMarkdown => Info.ValueKind == JsonValueKind.Object && Info.TryGetProperty("isMarkdown", out var markdown) && markdown.GetBoolean();

    string MarkdownMode => previewing ? "preview" : Info.GetProperty("isText").GetBoolean() ? "source" : "rich";

    void BuildMarkdownTools()
    {
        SourceModeButton.Content = Loc.T("Markdown.Mode.Source");
        PreviewModeButton.Content = Loc.T("Markdown.Mode.Preview");
        RichTextModeButton.Content = Loc.T("Markdown.Mode.RichText");
        ToolTipService.SetToolTip(MarkdownTools, Loc.T("Markdown.Mode"));
        Root.ActualThemeChanged += (_, _) => ShowPreviewTheme();
    }

    void OnMarkdownMode(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string mode }) _ = SetMarkdownMode(mode);
    }

    async Task SetMarkdownMode(string mode)
    {
        if (!IsMarkdown || mode == MarkdownMode)
        {
            ShowMarkdownMode();
            return;
        }
        await view.Flush();
        var rich = mode == "rich";
        if (rich == Info.GetProperty("isText").GetBoolean())
        {
            await engine.Call("markdownMode", new JsonObject { ["mode"] = rich ? "rich" : "source" });
            await view.Refresh(keepSelection: false);
            await RefreshInfo();
        }
        previewing = mode == "preview" && await ShowPreview();
        ShowMarkdownMode();
        if (!previewing) view.FocusEditor();
    }

    async Task<bool> ShowPreview()
    {
        var result = await engine.Call("markdownHTML");
        if (!result.Ok) return false;
        try
        {
            if (!previewReady)
            {
                await PreviewView.EnsureCoreWebView2Async();
                var settings = PreviewView.CoreWebView2.Settings;
                settings.IsScriptEnabled = false;
                settings.AreDefaultContextMenusEnabled = false;
                settings.AreDevToolsEnabled = false;
                settings.IsStatusBarEnabled = false;
                PreviewView.CoreWebView2.NavigationStarting += OpenLinkOutside;
                PreviewView.CoreWebView2.NewWindowRequested += (_, args) =>
                {
                    args.Handled = true;
                    Launch(args.Uri);
                };
                previewReady = true;
            }
            ShowPreviewTheme();
            PreviewView.NavigateToString(result.Result.GetProperty("page").GetString() ?? "");
            return true;
        }
        catch (Exception error)
        {
            ShowNotice(error.Message, InfoBarSeverity.Error);
            return false;
        }
    }

    void OpenLinkOutside(CoreWebView2 sender, CoreWebView2NavigationStartingEventArgs args)
    {
        if (!args.IsUserInitiated) return;
        args.Cancel = true;
        Launch(args.Uri);
    }

    static void Launch(string address)
    {
        if (Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" or "mailto")
        {
            _ = Launcher.LaunchUriAsync(uri);
        }
    }

    void ShowPreviewTheme()
    {
        if (!previewReady) return;
        PreviewView.CoreWebView2.Profile.PreferredColorScheme = Root.ActualTheme == ElementTheme.Dark
            ? CoreWebView2PreferredColorScheme.Dark : CoreWebView2PreferredColorScheme.Light;
    }

    void ShowMarkdownMode()
    {
        var markdown = IsMarkdown;
        if (!markdown) previewing = false;
        MarkdownTools.Visibility = markdown ? Visibility.Visible : Visibility.Collapsed;
        PreviewView.Visibility = previewing ? Visibility.Visible : Visibility.Collapsed;
        PageHost.Visibility = previewing ? Visibility.Collapsed : Visibility.Visible;
        if (previewing) LanguageBox.Visibility = Visibility.Collapsed;
        if (!markdown) return;
        var mode = MarkdownMode;
        SourceModeButton.IsChecked = mode == "source";
        PreviewModeButton.IsChecked = mode == "preview";
        RichTextModeButton.IsChecked = mode == "rich";
    }
}
