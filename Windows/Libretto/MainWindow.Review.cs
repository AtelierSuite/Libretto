using System.Text.Json;
using Libretto.Pages;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Libretto;

public sealed partial class MainWindow
{
    static readonly string AuthorStore = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Libretto", "author.txt");

    /// The name changes and comments are made under, as typed in the inspector.
    internal string AuthorName
    {
        get
        {
            try
            {
                return File.Exists(AuthorStore) ? File.ReadAllText(AuthorStore).Trim() : "";
            }
            catch
            {
                return "";
            }
        }
        set
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(AuthorStore)!);
                File.WriteAllText(AuthorStore, value.Trim());
            }
            catch
            {
            }
            view.Author = Author();
        }
    }

    string Author() => AuthorName is { Length: > 0 } name ? name : Loc.T("Comment.DefaultAuthor");

    /// Tells the page what the engine says of the document's review: whether changes are tracked, and where the comments are.
    void ShowReview()
    {
        view.Author = Author();
        var isPage = Info.ValueKind == JsonValueKind.Object && !Info.GetProperty("isText").GetBoolean();
        view.Tracking = isPage && Info.GetProperty("trackRevisions").GetBoolean();
        var marks = new List<PageView.CommentMark>();
        if (isPage)
        {
            foreach (var comment in Info.GetProperty("comments").EnumerateArray())
            {
                if (!comment.TryGetProperty("a", out var start) || !comment.TryGetProperty("f", out var end)) continue;
                marks.Add(new PageView.CommentMark(
                    comment.GetProperty("id").GetString() ?? "", start.GetProperty("p").GetString() ?? "", start.GetProperty("o").GetInt32(),
                    end.GetProperty("p").GetString() ?? "", end.GetProperty("o").GetInt32(), comment.GetProperty("done").GetBoolean()));
            }
        }
        view.SetComments(marks);
    }

    async Task EditLink()
    {
        if (view.IsCode) return;
        await view.Flush();
        var context = view.LinkContext();
        var address = new TextBox { Header = Loc.T("Link.Address"), Text = context.Address ?? "", PlaceholderText = "https://" };
        var text = new TextBox { Header = Loc.T("Link.Text"), Text = context.Text };
        var panel = new StackPanel { Spacing = 12, MinWidth = 320 };
        panel.Children.Add(address);
        panel.Children.Add(text);
        var dialog = new ContentDialog
        {
            Title = Loc.T("Panel.Link.Title"), Content = panel, PrimaryButtonText = Loc.T(context.Address == null ? "Link.Insert" : "Link.Update"),
            CloseButtonText = Loc.T("Web.Common.Cancel"), DefaultButton = ContentDialogButton.Primary,
        };
        if (context.Address != null) dialog.SecondaryButtonText = Loc.T("Link.Remove");
        var follow = false;
        if (context.Address?.StartsWith('#') == true)
        {
            var go = new Button { Content = Loc.T("Bookmarks.Go") };
            go.Click += (_, _) => { follow = true; dialog.Hide(); };
            panel.Children.Add(go);
        }
        var result = await Ask(dialog);
        if (follow) await OpenLink(context.Address);
        else if (result == ContentDialogResult.Secondary) await view.RemoveLink();
        else if (result == ContentDialogResult.Primary && address.Text.Trim().Length > 0) await view.SetLink(address.Text, text.Text);
    }

    async Task OpenLink(string? address)
    {
        if (address?.StartsWith('#') == true)
        {
            await view.Flush();
            var target = (await engine.Call("bookmarkTarget", Set("name", address[1..]))).Result;
            if (target.TryGetProperty("p", out var id))
                view.GoToBookmark(id.GetString() ?? "", target.GetProperty("o").GetInt32());
            return;
        }
        if (address == null || !Uri.TryCreate(address, UriKind.Absolute, out var uri)) return;
        if (uri.Scheme is "http" or "https" or "mailto") _ = Launcher.LaunchUriAsync(uri);
    }

    /// Asks for a comment's text.
    async Task<string?> AskComment(string title, string initial = "")
    {
        var box = new TextBox
        {
            Text = initial, PlaceholderText = Loc.T("Comments.New.Placeholder"), AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MinWidth = 320, MinHeight = 96, MaxHeight = 240,
        };
        var dialog = new ContentDialog
        {
            Title = title, Content = box, PrimaryButtonText = Loc.T("Common.OK"), CloseButtonText = Loc.T("Web.Common.Cancel"),
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await Ask(dialog) != ContentDialogResult.Primary) return null;
        var text = box.Text.Replace("\r\n", "\n").Replace('\r', '\n').Trim();
        return text.Length > 0 ? text : null;
    }

    async Task AddComment()
    {
        if (view.IsCode || !view.CanComment) return;
        if (await AskComment(Loc.T("Comments.Add")) is not { } text) return;
        await view.AddComment(text);
        inspector.ShowReviewTab();
    }

    internal async Task ReplyToComment(string id)
    {
        if (await AskComment(Loc.T("Comments.Reply")) is { } text) await view.CommentOperation("reply", id, text);
    }

    internal async Task EditComment(string id, string current)
    {
        if (await AskComment(Loc.T("Comments.Edit"), current) is { } text) await view.CommentOperation("edit", id, text);
    }

    internal Task ResolveComment(string id, bool done) => view.CommentOperation("resolve", id, done: done);

    internal Task DeleteComment(string id) => view.CommentOperation("delete", id);

    internal void SelectComment(string id)
    {
        view.SelectComment(id);
        view.FocusEditor();
    }

    internal List<string> SelectedComments() => view.SelectedComments();
}
