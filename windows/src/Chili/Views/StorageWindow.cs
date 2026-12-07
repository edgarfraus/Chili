using System.Collections.Specialized;
using Chili.Core;
using Chili.Core.Proxmox;
using Chili.Services;
using Chili.ViewModels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Chili.Views;

/// <summary>ISO images and container templates of a node: list per storage, delete, upload from
/// this PC, download from a URL or from Proxmox' template catalogue. Transfers show a progress bar
/// and keep going when the window is closed (they belong to the session).</summary>
public sealed class StorageWindow : ToolWindow
{
    private static readonly Dictionary<ServerSession, StorageWindow> open = [];

    /// <summary>One window per server: brings the existing one forward.</summary>
    public static StorageWindow Show(ServerSession session)
    {
        if (!open.TryGetValue(session, out var w))
        {
            w = new StorageWindow(session);
            open[session] = w;
            w.Closed += (_, _) => open.Remove(session);
        }
        w.Activate();
        return w;
    }

    private readonly ServerSession session;
    private readonly StorageModel model;
    private string tab = StorageFiles.Iso;
    private readonly ComboBox nodeBox = new() { MinWidth = 140, Visibility = Visibility.Collapsed };
    private readonly SelectorBar tabs = new();
    private readonly Button upload = new();
    private readonly Button fromUrl = new();
    private readonly InfoBar error = new() { Severity = InfoBarSeverity.Error, IsClosable = false, Margin = new Thickness(20, 0, 20, 8) };
    private readonly StackPanel transferRows = new() { Spacing = 10 };
    private readonly Border transfersCard;
    private readonly ScrollViewer scroller = new() { Padding = new Thickness(20, 12, 28, 20) };
    private readonly StackPanel catalogueRows = new() { Spacing = 2 };
    private readonly Dictionary<Transfer, TransferRow> rows = [];
    private string catalogueFilter = "";
    private bool closed;

    private StorageWindow(ServerSession session) : base(L.T("ISO Images & Templates"), 980, 700, "storage")
    {
        this.session = session;
        model = session.Storage;

        var grid = new Grid();
        for (int i = 0; i < 4; i++) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        grid.Children.Add(VMLogsWindow.LogHeader(L.T("ISO Images & Templates"), session.Profile.Title, nodeBox,
                                                 async () => await LoadAsync(), Close));

        // Tabs + actions
        var bar = new Grid { Padding = new Thickness(14, 0, 20, 8), ColumnSpacing = 8 };
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var isoTab = new SelectorBarItem { Text = L.T("ISO Images"), Tag = StorageFiles.Iso, IsSelected = true };
        var tmplTab = new SelectorBarItem { Text = L.T("Container Templates"), Tag = StorageFiles.Template };
        isoTab.Icon = new FontIcon { Glyph = "" };
        tmplTab.Icon = new FontIcon { Glyph = "" };
        tabs.Items.Add(isoTab);
        tabs.Items.Add(tmplTab);
        tabs.SelectionChanged += (_, _) =>
        {
            if (tabs.SelectedItem is { Tag: string t } && t != tab) { tab = t; Build(); }
        };
        bar.Children.Add(tabs);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        upload.Content = IconText("", L.T("Upload…"));
        upload.Style = Form.Res("AccentButtonStyle");
        ToolTipService.SetToolTip(upload, L.T("Upload a file from this PC to the server"));
        upload.Click += async (_, _) => await UploadAsync();
        fromUrl.Content = IconText("", L.T("Download from URL…"));
        ToolTipService.SetToolTip(fromUrl, L.T("Let Proxmox download a file from the internet"));
        fromUrl.Click += async (_, _) => await DownloadFromUrlAsync();
        actions.Children.Add(fromUrl);
        actions.Children.Add(upload);
        Grid.SetColumn(actions, 1);
        bar.Children.Add(actions);
        Grid.SetRow(bar, 1);
        grid.Children.Add(bar);

        Grid.SetRow(error, 2);
        grid.Children.Add(error);

        // Transfers
        var transfers = new StackPanel { Spacing = 10 };
        transfers.Children.Add(new TextBlock { Text = L.T("Transfers"), Style = Form.Res("BodyStrongTextBlockStyle") });
        transfers.Children.Add(transferRows);
        transfersCard = Card(transfers);
        transfersCard.Margin = new Thickness(20, 0, 20, 10);
        Grid.SetRow(transfersCard, 3);
        grid.Children.Add(transfersCard);

        scroller.BorderBrush = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"];
        scroller.BorderThickness = new Thickness(0, 1, 0, 0);
        Grid.SetRow(scroller, 4);
        grid.Children.Add(scroller);
        Content = grid;

        nodeBox.SelectionChanged += async (_, _) =>
        {
            if (nodeBox.SelectedItem is string n && n != model.Node) { model.Node = n; await LoadAsync(); }
        };
        model.Changed += OnModelChanged;
        model.Transfers.CollectionChanged += OnTransfersChanged;
        Closed += (_, _) =>
        {
            closed = true;
            model.Changed -= OnModelChanged;
            model.Transfers.CollectionChanged -= OnTransfersChanged;
            foreach (var row in rows.Values) row.Detach();
        };
        SyncTransfers();
        if (model.Loaded) Build(); else ShowMessage(L.T("Loading…"), busy: true);
        _ = LoadAsync();
    }

    private async Task LoadAsync()
    {
        if (!model.Loaded) ShowMessage(L.T("Loading…"), busy: true);
        await model.LoadAsync();
    }

    private void OnModelChanged()
    {
        if (closed) return;
        nodeBox.Visibility = model.Nodes.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        if (nodeBox.Items.Count != model.Nodes.Count)
        {
            nodeBox.Items.Clear();
            foreach (var n in model.Nodes) nodeBox.Items.Add(n);
        }
        nodeBox.SelectedItem = model.Node;
        Build();
    }

    // MARK: Lists

    private void Build()
    {
        error.Message = model.Error ?? "";
        error.IsOpen = model.Error is not null;
        var stores = model.StoragesFor(tab).ToList();
        upload.IsEnabled = fromUrl.IsEnabled = stores.Count > 0;
        if (!model.Loaded) return;

        var offset = scroller.VerticalOffset;
        var panel = new StackPanel { Spacing = 16 };
        if (stores.Count == 0)
            panel.Children.Add(Placeholder(tab == StorageFiles.Iso
                ? L.T("No storage on this node accepts ISO images. In Proxmox, enable the content type “ISO image” on a storage (Datacenter → Storage).")
                : L.T("No storage on this node accepts container templates. In Proxmox, enable the content type “Container template” on a storage (Datacenter → Storage).")));
        foreach (var store in stores) panel.Children.Add(StorageCard(store));
        if (tab == StorageFiles.Template && model.Appliances.Count > 0 && stores.Count > 0) panel.Children.Add(Catalogue());
        scroller.Content = panel;
        DispatcherQueue.TryEnqueue(() => scroller.ChangeView(null, offset, null, disableAnimation: true));
    }

    private void ShowMessage(string text, bool busy = false)
    {
        var p = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(40) };
        if (busy) p.Children.Add(new ProgressRing { IsActive = true });
        p.Children.Add(new TextBlock { Text = text, Foreground = Form.Secondary });
        scroller.Content = p;
    }

    private FrameworkElement StorageCard(Storage store)
    {
        var outer = new StackPanel { Spacing = 6 };
        var head = new Grid { ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var name = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        name.Children.Add(new FontIcon { Glyph = "", FontSize = 16 });
        name.Children.Add(new TextBlock { Text = store.Name, Style = Form.Res("BodyStrongTextBlockStyle") });
        if (store.Type is { } type) name.Children.Add(new TextBlock { Text = type, Foreground = Form.Secondary, VerticalAlignment = VerticalAlignment.Bottom });
        head.Children.Add(name);
        if (store.Total is long total && total > 0)
        {
            var usage = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
            long free = store.Avail ?? 0;
            double used = 1 - (double)free / total;
            var meter = new ProgressBar { Width = 140, Value = used * 100, VerticalAlignment = VerticalAlignment.Center };
            if (used > 0.9) meter.Foreground = (Brush)Application.Current.Resources["WarningBrush"];
            usage.Children.Add(meter);
            usage.Children.Add(new TextBlock
            {
                Text = L.F("%@ free of %@", Format.Bytes(free), Format.Bytes(total)), Foreground = Form.Secondary,
                Style = Form.Res("CaptionTextBlockStyle"),
            });
            Grid.SetColumn(usage, 1);
            head.Children.Add(usage);
        }
        outer.Children.Add(head);

        var files = model.FilesOn(tab, store.Name);
        var list = new StackPanel { Spacing = 0 };
        if (files.Count == 0)
            list.Children.Add(new TextBlock
            {
                Text = tab == StorageFiles.Iso ? L.T("No ISO images on this storage.") : L.T("No container templates on this storage."),
                Foreground = Form.Secondary, Margin = new Thickness(4, 6, 4, 6),
            });
        for (int i = 0; i < files.Count; i++)
        {
            if (i > 0) list.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            list.Children.Add(FileRow(files[i]));
        }
        outer.Children.Add(Card(list, new Thickness(12, 4, 6, 4)));
        return outer;
    }

    private FrameworkElement FileRow(StorageItem file)
    {
        var row = new Grid { ColumnSpacing = 12, MinHeight = 40 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(130) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new FontIcon { Glyph = tab == StorageFiles.Iso ? "" : "", FontSize = 16, Foreground = Form.Secondary });
        var name = new TextBlock { Text = file.FileName, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, IsTextSelectionEnabled = true };
        ToolTipService.SetToolTip(name, file.VolId);
        Grid.SetColumn(name, 1);
        row.Children.Add(name);
        var size = new TextBlock { Text = file.Size is long s ? Format.Bytes(s) : "", Foreground = Form.Secondary, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(size, 2);
        row.Children.Add(size);
        var date = new TextBlock
        {
            Text = file.CTime is long t ? DateTimeOffset.FromUnixTimeSeconds(t).ToLocalTime().ToString("g") : "",
            Foreground = Form.Secondary, VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(date, 3);
        row.Children.Add(date);
        var delete = new Button
        {
            Content = new FontIcon { Glyph = "", FontSize = 14 }, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0), Padding = new Thickness(8, 6, 8, 6), VerticalAlignment = VerticalAlignment.Center,
        };
        ToolTipService.SetToolTip(delete, L.T("Delete"));
        delete.Click += async (_, _) => await DeleteAsync(file, delete);
        Grid.SetColumn(delete, 4);
        row.Children.Add(delete);
        return row;
    }

    private FrameworkElement Catalogue()
    {
        var outer = new StackPanel { Spacing = 6, Margin = new Thickness(0, 8, 0, 0) };
        var head = new Grid { ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var titles = new StackPanel { Spacing = 2 };
        titles.Children.Add(new TextBlock { Text = L.T("Proxmox Template Catalogue"), Style = Form.Res("BodyStrongTextBlockStyle") });
        titles.Children.Add(Form.Caption(L.T("Ready-made system templates, downloaded by Proxmox from its own servers.")));
        head.Children.Add(titles);
        var filter = new TextBox { Width = 220, PlaceholderText = L.T("Filter"), Text = catalogueFilter, VerticalAlignment = VerticalAlignment.Center };
        filter.TextChanged += (_, _) => { catalogueFilter = filter.Text; FillCatalogue(); };
        Grid.SetColumn(filter, 1);
        head.Children.Add(filter);
        outer.Children.Add(head);
        outer.Children.Add(Card(catalogueRows, new Thickness(12, 4, 6, 4)));
        FillCatalogue();
        return outer;
    }

    private void FillCatalogue()
    {
        catalogueRows.Children.Clear();
        var present = model.StoragesFor(StorageFiles.Template).SelectMany(s => model.FilesOn(StorageFiles.Template, s.Name))
                           .Select(f => f.FileName).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var shown = model.Appliances.Where(a => catalogueFilter.Length == 0
            || a.Template.Contains(catalogueFilter, StringComparison.CurrentCultureIgnoreCase)
            || (a.Headline ?? "").Contains(catalogueFilter, StringComparison.CurrentCultureIgnoreCase)).ToList();
        if (shown.Count == 0)
            catalogueRows.Children.Add(new TextBlock { Text = L.T("No templates match the filter."), Foreground = Form.Secondary, Margin = new Thickness(4, 6, 4, 6) });
        foreach (var a in shown)
        {
            var row = new Grid { ColumnSpacing = 12, MinHeight = 44 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 1 };
            text.Children.Add(new TextBlock { Text = a.Headline ?? a.Template, TextTrimming = TextTrimming.CharacterEllipsis });
            text.Children.Add(new TextBlock { Text = a.Template, Style = Form.Res("CaptionTextBlockStyle"), Foreground = Form.Secondary, TextTrimming = TextTrimming.CharacterEllipsis });
            row.Children.Add(text);
            FrameworkElement action;
            bool downloading = model.Transfers.Any(t => t.IsActive && t.Name == a.Template);
            if (present.Contains(a.Template) || downloading)
            {
                action = new TextBlock
                {
                    Text = downloading ? L.T("Downloading…") : L.T("On the server"), Foreground = Form.Secondary, VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 10, 0),
                };
            }
            else
            {
                var stores = model.StoragesFor(StorageFiles.Template).ToList();
                var button = new Button { Content = IconText("", L.T("Download")), VerticalAlignment = VerticalAlignment.Center };
                if (stores.Count == 1)
                {
                    button.Click += async (_, _) => await DownloadTemplateAsync(a, stores[0].Name);
                }
                else
                {
                    var menu = new MenuFlyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight };
                    menu.Items.Add(new MenuFlyoutItem { Text = L.T("Save to:"), IsEnabled = false });
                    foreach (var s in stores)
                    {
                        var item = new MenuFlyoutItem { Text = Form.StorageLabel(s) };
                        item.Click += async (_, _) => await DownloadTemplateAsync(a, s.Name);
                        menu.Items.Add(item);
                    }
                    button.Flyout = menu;
                }
                action = button;
            }
            Grid.SetColumn(action, 1);
            row.Children.Add(action);
            catalogueRows.Children.Add(row);
        }
    }

    // MARK: Transfers

    private void OnTransfersChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (closed) return;
        SyncTransfers();
        if (tab == StorageFiles.Template && model.Loaded) FillCatalogue();
    }

    private void SyncTransfers()
    {
        foreach (var gone in rows.Keys.Except(model.Transfers).ToList())
        {
            rows[gone].Detach();
            rows.Remove(gone);
        }
        transferRows.Children.Clear();
        foreach (var t in model.Transfers)
        {
            if (!rows.TryGetValue(t, out var row)) rows[t] = row = new TransferRow(t, model);
            transferRows.Children.Add(row.Element);
        }
        transfersCard.Visibility = model.Transfers.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>One transfer: icon, name and target, progress bar, details, Cancel / dismiss.</summary>
    private sealed class TransferRow
    {
        private readonly Transfer t;
        private readonly StorageModel model;
        public Grid Element { get; } = new() { ColumnSpacing = 12 };
        private readonly ProgressBar bar = new() { Maximum = 1, Margin = new Thickness(0, 4, 0, 2) };
        private readonly TextBlock detail = new() { Style = Form.Res("CaptionTextBlockStyle"), TextWrapping = TextWrapping.Wrap, MaxLines = 4, IsTextSelectionEnabled = true };
        private readonly TextBlock percent = new() { Style = Form.Res("CaptionTextBlockStyle"), Foreground = Form.Secondary, HorizontalAlignment = HorizontalAlignment.Right };
        private readonly FontIcon icon = new() { FontSize = 18, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) };
        private readonly Button button = new() { VerticalAlignment = VerticalAlignment.Center, MinWidth = 90 };

        public TransferRow(Transfer t, StorageModel model)
        {
            this.t = t;
            this.model = model;
            Element.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Element.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Element.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Element.Children.Add(icon);
            var middle = new StackPanel();
            var title = new Grid { ColumnSpacing = 8 };
            title.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            title.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var name = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis };
            name.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = t.Name, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
            name.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run
            {
                Text = "  " + (t.Kind == Transfer.Kinds.Upload ? L.F("to %@", t.Storage) : L.F("by Proxmox to %@", t.Storage)),
                Foreground = Form.Secondary,
            });
            title.Children.Add(name);
            Grid.SetColumn(percent, 1);
            title.Children.Add(percent);
            middle.Children.Add(title);
            middle.Children.Add(bar);
            middle.Children.Add(detail);
            Grid.SetColumn(middle, 1);
            Element.Children.Add(middle);
            Grid.SetColumn(button, 2);
            Element.Children.Add(button);
            button.Click += (_, _) => { if (t.IsActive) model.Cancel(t); else model.Dismiss(t); };
            t.Updated += Update;
            Update();
        }

        public void Detach() => t.Updated -= Update;

        private void Update()
        {
            bool active = t.IsActive;
            icon.Glyph = t.Phase switch
            {
                Transfer.Phases.Done => "",
                Transfer.Phases.Failed => "",
                Transfer.Phases.Cancelled => "",
                _ => t.Kind == Transfer.Kinds.Upload ? "" : "",
            };
            icon.Foreground = t.Phase switch
            {
                Transfer.Phases.Done => (Brush)Application.Current.Resources["RunningBrush"],
                Transfer.Phases.Failed => (Brush)Application.Current.Resources["DangerBrush"],
                _ => (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"],
            };
            bool indeterminate = t.Phase == Transfer.Phases.Saving || active && t.Fraction is null;
            bar.IsIndeterminate = indeterminate;
            if (!indeterminate) bar.Value = t.Fraction ?? (t.Phase == Transfer.Phases.Done ? 1 : 0);
            bar.ShowError = t.Phase == Transfer.Phases.Failed;
            bar.ShowPaused = t.Phase == Transfer.Phases.Cancelled;
            percent.Text = active && t.Phase == Transfer.Phases.Sending && t.Fraction is double f ? Format.Percent(f) : "";
            detail.Text = t.Detail;
            detail.Foreground = t.Phase == Transfer.Phases.Failed ? (Brush)Application.Current.Resources["DangerBrush"] : Form.Secondary;
            button.Content = active ? L.T("Cancel") : L.T("Dismiss");
            button.IsEnabled = !(active && t.Phase == Transfer.Phases.Saving);
        }
    }

    // MARK: Actions

    private async Task UploadAsync()
    {
        var picker = new Windows.Storage.Pickers.FileOpenPicker
        {
            SuggestedStartLocation = Windows.Storage.Pickers.PickerLocationId.Downloads,
            ViewMode = Windows.Storage.Pickers.PickerViewMode.List,
        };
        foreach (var ext in tab == StorageFiles.Iso ? new[] { ".iso", ".img" } : [".gz", ".xz", ".zst"]) picker.FileTypeFilter.Add(ext);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        var file = await picker.PickSingleFileAsync();
        if (file is null) return;
        await ConfirmUploadAsync(file.Path);
    }

    /// <summary>Name, size and target storage, then the upload starts.</summary>
    public async Task ConfirmUploadAsync(string path)
    {
        var content = tab;
        long size = new FileInfo(path).Length;
        var stores = model.StoragesFor(content).ToList();
        if (stores.Count == 0) return;
        string storage = (stores.FirstOrDefault(s => s.Name == "local") ?? stores.MaxBy(s => s.Avail ?? 0))!.Name;
        string name = StorageFiles.SanitizedName(Path.GetFileName(path));

        var f = new Form(110);
        f.Panel.MinWidth = 460;
        var problem = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = (Brush)Application.Current.Resources["SystemFillColorCriticalBrush"] };
        var dialog = new ContentDialog
        {
            Title = content == StorageFiles.Iso ? L.T("Upload ISO Image") : L.T("Upload Container Template"),
            PrimaryButtonText = L.T("Upload"), CloseButtonText = L.T("Cancel"), DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot, Content = f.Panel,
        };
        void Check()
        {
            var store = stores.FirstOrDefault(s => s.Name == storage);
            var p = StorageFiles.NameProblem(name, content)
                    ?? (model.Exists(content, storage, name) ? L.F("A file named %@ is already on %@.", name, storage) : null)
                    ?? (store?.Avail is long free && free < size ? L.F("Not enough space on %@: %@ free.", storage, Format.Bytes(free)) : null);
            problem.Text = p ?? "";
            problem.Visibility = p is null ? Visibility.Collapsed : Visibility.Visible;
            dialog.IsPrimaryButtonEnabled = p is null;
        }
        f.Text(L.T("File name"), name, v => { name = v.Trim(); Check(); }, width: 360);
        f.Row(L.T("Size"), new TextBlock { Text = Format.Bytes(size) });
        f.Choice(L.T("Storage"), stores.Select(s => (Form.StorageLabel(s), s.Name)), storage, v => { storage = v; Check(); }, 360);
        if (session.Api.BehindCloudflare && size > StorageFiles.CloudflareBodyLimit)
            f.Panel.Children.Add(new InfoBar
            {
                Severity = InfoBarSeverity.Warning, IsOpen = true, IsClosable = false, Title = L.T("Through Cloudflare"),
                Message = L.T("This server is reached through Cloudflare, which refuses uploads over 100 MB. The upload will probably fail: use Download from URL, or connect to Proxmox directly."),
            });
        f.Panel.Children.Add(problem);
        Check();
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        model.Upload(path, storage, content, name);
    }

    private async Task DownloadFromUrlAsync(string initialUrl = "")
    {
        var content = tab;
        var stores = model.StoragesFor(content).ToList();
        if (stores.Count == 0) return;
        string storage = (stores.FirstOrDefault(s => s.Name == "local") ?? stores.MaxBy(s => s.Avail ?? 0))!.Name;
        string url = "", name = "", checksum = "", algorithm = "";
        bool verify = true, nameEdited = false, settingName = false;
        long? size = null;

        var f = new Form(130);
        f.Panel.Width = 560;
        var problem = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Form.Secondary };
        var dialog = new ContentDialog
        {
            Title = L.T("Download from URL"),
            PrimaryButtonText = L.T("Download"), CloseButtonText = L.T("Cancel"), DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot, Content = f.Panel,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 680.0;
        var info = new TextBlock { Foreground = Form.Secondary, Style = Form.Res("CaptionTextBlockStyle"), TextWrapping = TextWrapping.Wrap };
        void Check()
        {
            string? p = !Uri.TryCreate(url, UriKind.Absolute, out var u) || u.Scheme is not ("http" or "https")
                ? L.T("Enter the address of the file (http:// or https://).")
                : StorageFiles.NameProblem(name, content)
                  ?? (model.Exists(content, storage, name) ? L.F("A file named %@ is already on %@.", name, storage) : null)
                  ?? (algorithm.Length > 0 && checksum.Trim().Length == 0 ? L.T("Enter the checksum, or choose None.") : null);
            problem.Text = p ?? "";
            problem.Visibility = p is null ? Visibility.Collapsed : Visibility.Visible;
            dialog.IsPrimaryButtonEnabled = p is null;
        }
        TextBox? nameBox = null;
        var debounce = DispatcherQueue.CreateTimer();
        debounce.Interval = TimeSpan.FromMilliseconds(700);
        debounce.IsRepeating = false;
        debounce.Tick += async (_, _) =>
        {
            if (!Uri.TryCreate(url, UriKind.Absolute, out var u) || u.Scheme is not ("http" or "https")) return;
            var asked = url;
            info.Text = L.T("Checking the address…");
            try
            {
                var meta = Demo.IsOn ? new UrlMetadata { FileName = Path.GetFileName(u.AbsolutePath), Size = 2_900_000_000 }
                                     : await session.WithLoginAsync(() => session.Api.UrlMetadataAsync(model.Node, asked, verify));
                if (asked != url) return;
                size = meta.Size;
                info.Text = meta.Size is long s ? L.F("Size: %@", Format.Bytes(s)) : L.T("The server doesn't say how large the file is.");
                if (!nameEdited && meta.FileName is { Length: > 0 } fn && nameBox is not null)
                {
                    settingName = true;
                    nameBox.Text = StorageFiles.SanitizedName(fn);
                    settingName = false;
                }
            }
            catch (Exception e) { if (asked == url) { size = null; info.Text = e.Message; } }
        };
        var urlBox = f.Text(L.T("URL"), "", v => { url = v.Trim(); size = null; info.Text = ""; Check(); debounce.Stop(); debounce.Start(); },
               "https://…", 400);
        var infoRow = f.Row(null, info);
        infoRow.Visibility = Visibility.Collapsed;
        info.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            infoRow.Visibility = info.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed);
        nameBox = f.Text(L.T("File name"), "", v => { name = v.Trim(); if (!settingName) nameEdited = true; Check(); }, width: 400);
        f.Choice(L.T("Storage"), stores.Select(s => (Form.StorageLabel(s), s.Name)), storage, v => { storage = v; Check(); }, 400);
        f.Choice(L.T("Checksum"), new[] { (L.T("None"), ""), ("SHA-256", "sha256"), ("SHA-512", "sha512"), ("SHA-1", "sha1"), ("MD5", "md5") },
                 algorithm, v => { algorithm = v; Check(); }, 160);
        f.Text(L.T("Expected checksum"), "", v => { checksum = v.Trim(); Check(); }, width: 400);
        f.Check(L.T("Verify the site's TLS certificate"), verify, v => verify = v);
        f.Panel.Children.Add(Form.Caption(L.T("Proxmox downloads the file itself, so it doesn't pass through this PC. This needs the Sys.Modify permission on the server.")));
        f.Panel.Children.Add(problem);
        Check();
        if (initialUrl.Length > 0) { urlBox.Text = url = initialUrl; Check(); debounce.Start(); }
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        debounce.Stop();
        try
        {
            await model.DownloadUrlAsync(url, storage, content, name, size, algorithm.Length > 0 ? checksum : null,
                                         algorithm.Length > 0 ? algorithm : null, verify);
        }
        catch (Exception e) { await ShowAlertAsync(L.T("The download could not start"), e.Message); }
    }

    private async Task DownloadTemplateAsync(Appliance a, string storage)
    {
        try { await model.DownloadTemplateAsync(a, storage); FillCatalogue(); }
        catch (Exception e) { await ShowAlertAsync(L.T("The download could not start"), e.Message); }
    }

    private async Task DeleteAsync(StorageItem file, Button button)
    {
        button.IsEnabled = false;
        try
        {
            var users = tab == StorageFiles.Iso ? await model.UsersOfAsync(file) : [];
            var message = L.F("%@ is permanently deleted from the storage %@.", file.FileName, file.StorageName);
            if (users.Count > 0)
                message += "\n\n" + L.F("Still in the CD/DVD drive of: %@. Those VMs won't start until the drive is emptied or changed in Proxmox.", string.Join(", ", users));
            var dialog = new ContentDialog
            {
                Title = L.F("Delete %@?", file.FileName), Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = users.Count > 0 ? L.T("Delete Anyway") : L.T("Delete"), CloseButtonText = L.T("Cancel"),
                DefaultButton = ContentDialogButton.Close, XamlRoot = Content.XamlRoot,
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            await model.DeleteAsync(file);
        }
        catch (Exception e) { await ShowAlertAsync(L.T("Something went wrong"), e.Message); }
        finally { button.IsEnabled = true; }
    }

    /// <summary>Dev aid: shows the template tab.</summary>
    public void DebugSelectTemplates() => tabs.Items[1].IsSelected = true;

    /// <summary>Dev aid: the upload dialog for a made-up 5.6 GB file with a name to sanitise.</summary>
    public async Task DebugUploadDialogAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "Win11_25H2 Italian (x64).iso");
        await using (var fs = File.Create(path)) fs.SetLength((long)(5.6 * (1L << 30)));
        try { await ConfirmUploadAsync(path); }
        finally { File.Delete(path); }
    }

    /// <summary>Dev aid: the Download from URL dialog.</summary>
    public Task DebugUrlDialogAsync() => DownloadFromUrlAsync(Demo.IsOn ? "https://releases.ubuntu.com/25.10/ubuntu-25.10-live-server-amd64.iso" : "");

    // MARK: Helpers

    private static StackPanel IconText(string glyph, string text)
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        p.Children.Add(new FontIcon { Glyph = glyph, FontSize = 14 });
        p.Children.Add(new TextBlock { Text = text });
        return p;
    }

    private static Border Card(UIElement child, Thickness? padding = null) => new()
    {
        Child = child, Padding = padding ?? new Thickness(14), CornerRadius = new CornerRadius(8),
        Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
        BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"], BorderThickness = new Thickness(1),
    };

    private static TextBlock Placeholder(string text) => new()
    {
        Text = text, TextWrapping = TextWrapping.Wrap, Foreground = Form.Secondary, Margin = new Thickness(4, 20, 4, 20),
        HorizontalAlignment = HorizontalAlignment.Center, TextAlignment = TextAlignment.Center, MaxWidth = 560,
    };
}
