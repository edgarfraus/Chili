using System.Collections.ObjectModel;
using Chili.Core;
using Chili.Core.Proxmox;
using Chili.Services;
using Microsoft.UI.Dispatching;

namespace Chili.ViewModels;

/// <summary>An upload or a download onto a Proxmox storage, shown with a progress bar.</summary>
public sealed class Transfer
{
    public enum Kinds { Upload, Url, Template }
    public enum Phases { Sending, Saving, Done, Failed, Cancelled }

    public required string Name { get; init; }
    public required string Storage { get; init; }
    public required string Node { get; init; }
    public required string Content { get; init; }
    public required Kinds Kind { get; init; }

    public Phases Phase { get; internal set; } = Phases.Sending;
    /// <summary>Bytes uploaded (or downloaded by the server, estimated from the task's percentage).</summary>
    public long Sent { get; internal set; }
    public long? Total { get; internal set; }
    /// <summary>0…1, null when unknown (indeterminate bar).</summary>
    public double? Fraction { get; internal set; }
    /// <summary>Bytes per second, smoothed.</summary>
    public double Speed { get; internal set; }
    public string? Error { get; internal set; }

    public bool IsActive => Phase is Phases.Sending or Phases.Saving;
    public event Action? Updated;
    internal void Notify() => Updated?.Invoke();

    internal CancellationTokenSource Cancellation { get; } = new();
    internal string? Upid { get; set; }
    internal int LogLines;
    internal (DateTime At, long Sent)? LastSample;

    public string Detail => Phase switch
    {
        Phases.Saving => L.T("Saving on the server…"),
        Phases.Done => L.T("Done"),
        Phases.Cancelled => L.T("Cancelled"),
        Phases.Failed => Error ?? L.T("Failed"),
        _ when Kind == Kinds.Upload || Total is not null && Fraction is not null => Progress(),
        _ when Fraction is double f => Format.Percent(f),
        _ => L.T("Proxmox is downloading the file…"),
    };

    private string Progress()
    {
        var parts = new List<string> { L.F("%@ of %@", Format.Bytes(Sent), Format.Bytes(Total)) };
        if (Speed > 1)
        {
            parts.Add(Format.Rate(Speed));
            if (Total is long total && total > Sent) parts.Add(L.F("%@ left", Format.Duration(TimeSpan.FromSeconds((total - Sent) / Speed))));
        }
        return string.Join(" · ", parts);
    }
}

/// <summary>ISO images and container templates of one server's node, and the transfers onto its
/// storages. Belongs to the session: closing the window doesn't stop the transfers.</summary>
public sealed class StorageModel
{
    public ServerSession Session { get; }
    private ProxmoxClient Api => Session.Api;

    public List<string> Nodes { get; private set; } = [];
    public string Node { get; set; } = "";
    /// <summary>Storages of the node that accept ISO images and/or container templates.</summary>
    public List<Storage> Storages { get; private set; } = [];
    /// <summary>Files per storage name, per content type.</summary>
    public Dictionary<string, Dictionary<string, List<StorageItem>>> Files { get; } =
        new() { [StorageFiles.Iso] = [], [StorageFiles.Template] = [] };
    public List<Appliance> Appliances { get; private set; } = [];
    public string? Error { get; private set; }
    public bool Loaded { get; private set; }
    public ObservableCollection<Transfer> Transfers { get; } = [];

    /// <summary>The lists changed (after a load, a delete, a finished transfer).</summary>
    public event Action? Changed;

    private readonly DispatcherQueueTimer timer;
    private bool polling;

    public StorageModel(ServerSession session)
    {
        Session = session;
        timer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(400);
        timer.Tick += async (_, _) => await TickAsync();
    }

    public IEnumerable<Storage> StoragesFor(string content) => Storages.Where(s => s.Accepts(content));

    public List<StorageItem> FilesOn(string content, string storage) =>
        Files[content].TryGetValue(storage, out var list) ? list : [];

    public bool Exists(string content, string storage, string fileName) =>
        FilesOn(content, storage).Any(f => f.FileName.Equals(fileName, StringComparison.OrdinalIgnoreCase));

    // MARK: Loading

    public async Task LoadAsync()
    {
        Error = null;
        try
        {
            if (Demo.IsOn) FillDemo();
            else
            {
                Nodes = await Session.LoadNodesAsync();
                if (!Nodes.Contains(Node)) Node = Nodes.FirstOrDefault() ?? "";
                await Session.WithLoginAsync(LoadNodeAsync);
            }
        }
        catch (Exception e) { Error = e.Message; }
        Loaded = true;
        Changed?.Invoke();
    }

    private async Task LoadNodeAsync()
    {
        if (Node.Length == 0) return;
        var isoStores = Api.StoragesAsync(Node, StorageFiles.Iso);
        var tmplStores = Api.StoragesAsync(Node, StorageFiles.Template);
        var catalogue = Api.AppliancesAsync(Node);
        var stores = (await isoStores).Concat(await tmplStores).DistinctBy(s => s.Name)
                                      .OrderBy(s => s.Name, StringComparer.Ordinal).ToList();
        foreach (var content in Files.Keys)
        {
            var found = new Dictionary<string, List<StorageItem>>();
            foreach (var store in stores.Where(s => s.Accepts(content)))
                try { found[store.Name] = await Api.StorageContentAsync(Node, store.Name, content); }
                catch (ProxmoxException) { found[store.Name] = []; }
            Files[content] = found;
        }
        Storages = stores;
        try { Appliances = await catalogue; } catch (ProxmoxException) { Appliances = []; }
    }

    /// <summary>Reloads quietly (after a transfer or a delete).</summary>
    private async Task ReloadAsync()
    {
        if (Demo.IsOn) { Changed?.Invoke(); return; }
        try { await Session.WithLoginAsync(LoadNodeAsync); }
        catch (Exception e) { Error = e.Message; }
        Changed?.Invoke();
    }

    // MARK: Transfers

    /// <summary>Uploads a local file; the transfer shows the bytes sent, then Proxmox' copy into place.</summary>
    public async void Upload(string path, string storage, string content, string fileName)
    {
        var t = new Transfer
        {
            Name = fileName, Storage = storage, Node = Node, Content = content, Kind = Transfer.Kinds.Upload,
            Total = new FileInfo(path).Length,
        };
        Start(t);
        if (Demo.IsOn) return;
        UploadContent? body = null;
        try
        {
            await Session.RenewTicketIfOldAsync();   // a 401 would mean sending gigabytes again
            sentOf[t] = () => body?.Sent ?? 0;
            var upid = await Api.UploadAsync(t.Node, storage, content, path, fileName, b => body = b, t.Cancellation.Token);
            t.Sent = t.Total ?? t.Sent;
            t.Phase = Transfer.Phases.Saving;
            t.Notify();
            await Api.WaitForTaskAsync(t.Node, upid, TimeSpan.FromHours(2));
            Finish(t, null);
        }
        catch (OperationCanceledException) { Finish(t, null, cancelled: true); }
        catch (HttpProxmoxException e) when (e.Status == 0 && Api.BehindCloudflare && t.Total > StorageFiles.CloudflareBodyLimit)
        {
            // Cloudflare drops the connection instead of answering 413.
            Finish(t, new HttpProxmoxException(0, L.T("The file is too large for Cloudflare, which accepts at most 100 MB per upload. Use Download from URL instead, or connect to Proxmox directly.")));
        }
        catch (Exception e) { Finish(t, e); }
        finally { sentOf.Remove(t); }
    }

    private readonly Dictionary<Transfer, Func<long>> sentOf = [];

    /// <summary>Proxmox downloads a URL onto the storage; progress from the task log.</summary>
    public async Task DownloadUrlAsync(string url, string storage, string content, string fileName, long? size,
                                       string? checksum, string? algorithm, bool verifyCertificates)
    {
        var t = new Transfer { Name = fileName, Storage = storage, Node = Node, Content = content, Kind = Transfer.Kinds.Url, Total = size };
        if (!Demo.IsOn)
            t.Upid = await Session.WithLoginAsync(() => Api.DownloadUrlAsync(Node, storage, content, url, fileName, checksum, algorithm, verifyCertificates));
        Start(t);
    }

    public async Task DownloadTemplateAsync(Appliance appliance, string storage)
    {
        var t = new Transfer
        {
            Name = appliance.Template, Storage = storage, Node = Node, Content = StorageFiles.Template, Kind = Transfer.Kinds.Template,
        };
        if (!Demo.IsOn) t.Upid = await Session.WithLoginAsync(() => Api.DownloadTemplateAsync(Node, storage, appliance.Template));
        Start(t);
    }

    public async void Cancel(Transfer t)
    {
        if (!t.IsActive) return;
        t.Cancellation.Cancel();
        if (Demo.IsOn) { Finish(t, null, cancelled: true); return; }
        if (t.Upid is { } upid)
        {
            try { await Api.StopTaskAsync(t.Node, upid); }
            catch (Exception e) { Debug.Log($"storage: stopping {upid}: {e.Message}"); }
        }
    }

    public void Dismiss(Transfer t)
    {
        if (!t.IsActive) Transfers.Remove(t);
    }

    private void Start(Transfer t)
    {
        Transfers.Insert(0, t);
        timer.Start();
    }

    private void Finish(Transfer t, Exception? error, bool cancelled = false)
    {
        if (!t.IsActive) return;
        t.Phase = cancelled || t.Cancellation.IsCancellationRequested ? Transfer.Phases.Cancelled
                : error is null ? Transfer.Phases.Done : Transfer.Phases.Failed;
        t.Error = error?.Message;
        if (t.Phase == Transfer.Phases.Done) { t.Fraction = 1; if (t.Total is long total) t.Sent = total; }
        Debug.Log($"storage: {t.Kind} {t.Name} → {t.Phase} {t.Error}");
        t.Notify();
        _ = ReloadAsync();
    }

    private async Task TickAsync()
    {
        if (!Transfers.Any(t => t.IsActive)) { timer.Stop(); return; }
        var now = DateTime.UtcNow;
        foreach (var t in Transfers.Where(t => t.IsActive && t.Phase == Transfer.Phases.Sending).ToList())
        {
            if (Demo.IsOn && DemoStep(t)) { Finish(t, null); continue; }
            else if (sentOf.TryGetValue(t, out var sent))
            {
                t.Sent = sent();
                // All bytes handed over: pveproxy finishes receiving, then Proxmox copies the file into place.
                if (t.Total is long all && t.Sent >= all) { t.Phase = Transfer.Phases.Saving; t.Notify(); continue; }
            }
            if (t.Kind == Transfer.Kinds.Upload && t.Total is long total && total > 0) t.Fraction = (double)t.Sent / total;
            Sample(t, now);
            t.Notify();
        }
        if (polling || Demo.IsOn) return;
        polling = true;
        try
        {
            // Server-side downloads: follow the task (status + new log lines).
            foreach (var t in Transfers.Where(t => t.IsActive && t.Upid is not null).ToList())
            {
                try
                {
                    var lines = await Api.TaskLogFromAsync(t.Node, t.Upid!, t.LogLines);
                    t.LogLines += lines.Count;
                    if (StorageFiles.ProgressFromLog(lines) is double f)
                    {
                        t.Fraction = f;
                        if (t.Total is long total) t.Sent = (long)(f * total);
                    }
                    var state = await Api.TaskStateAsync(t.Node, t.Upid!);
                    if (!state.Running)
                    {
                        Exception? error = null;
                        if (!state.Succeeded)
                        {
                            List<string> log;
                            try { log = await Api.TaskLogAsync(t.Node, t.Upid!, 50_000); } catch { log = []; }
                            var tail = string.Join("\n", log.Where(l => !l.Contains(" .......... ") && !l.Contains("........ ")).TakeLast(4));
                            error = new HttpProxmoxException(0, string.Join("\n", new[] { state.ExitStatus ?? "", tail }.Where(s => s.Length > 0)));
                        }
                        Finish(t, error);
                    }
                    else t.Notify();
                }
                catch (Exception e) { Debug.Log($"storage: following {t.Upid}: {e.Message}"); }
            }
        }
        finally { polling = false; }
    }

    private static void Sample(Transfer t, DateTime now)
    {
        if (t.LastSample is { } last && (now - last.At).TotalSeconds >= 0.8)
        {
            double rate = Math.Max(0, (t.Sent - last.Sent) / (now - last.At).TotalSeconds);
            t.Speed = t.Speed <= 0 ? rate : t.Speed * 0.7 + rate * 0.3;
            t.LastSample = (now, t.Sent);
        }
        else if (t.LastSample is null) t.LastSample = (now, t.Sent);
    }

    // MARK: Deleting

    /// <summary>VMs of the node whose drives still point at an ISO ("101 ubuntu-server (ide2)").</summary>
    public async Task<List<string>> UsersOfAsync(StorageItem iso)
    {
        if (Demo.IsOn) return iso.FileName.StartsWith("ubuntu") ? ["101 ubuntu-server (ide2)"] : [];
        var users = new List<string>();
        foreach (var vm in Session.VMs.Where(v => !v.IsContainer && v.Node == Node))
        {
            try
            {
                var config = await Api.ConfigAsync(vm);
                foreach (var (key, value) in config)
                    if (value == iso.VolId || value.StartsWith(iso.VolId + ",", StringComparison.Ordinal))
                        users.Add($"{vm.VmId} {vm.DisplayName} ({key})");
            }
            catch (ProxmoxException) { }
        }
        return users;
    }

    public async Task DeleteAsync(StorageItem item)
    {
        if (Demo.IsOn)
        {
            foreach (var files in Files.Values)
                if (files.TryGetValue(item.StorageName, out var list)) list.Remove(item);
            Changed?.Invoke();
            return;
        }
        var upid = await Session.WithLoginAsync(() => Api.DeleteVolumeAsync(Node, item.VolId));
        if (upid is not null) await Api.WaitForTaskAsync(Node, upid, TimeSpan.FromMinutes(5));
        await ReloadAsync();
    }

    // MARK: Demo (screenshots)

    private void FillDemo()
    {
        Nodes = ["pve1"];
        Node = "pve1";
        Storages =
        [
            new() { Name = "local", Type = "dir", Content = "iso,vztmpl,backup", Avail = 61L << 30, Total = 94L << 30, Used = 33L << 30 },
            new() { Name = "nas", Type = "nfs", Content = "iso,backup", Avail = 2150L << 30, Total = 3600L << 30, Used = 1450L << 30 },
        ];
        long ago = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        StorageItem F(string volid, double gb, int days) => new() { VolId = volid, Size = (long)(gb * (1L << 30)), CTime = ago - days * 86_400L };
        Files[StorageFiles.Iso] = new()
        {
            ["local"] = [F("local:iso/debian-13.1.0-amd64-netinst.iso", 0.75, 12), F("local:iso/ubuntu-24.04.3-live-server-amd64.iso", 3.1, 40),
                         F("local:iso/virtio-win-0.1.271.iso", 0.7, 75)],
            ["nas"] = [F("nas:iso/Win11_24H2_Italian_x64.iso", 5.4, 120), F("nas:iso/TrueNAS-SCALE-25.04.iso", 1.9, 200)],
        };
        Files[StorageFiles.Template] = new()
        {
            ["local"] = [F("local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst", 0.12, 30), F("local:vztmpl/alpine-3.22-default_20250617_amd64.tar.xz", 0.003, 90)],
        };
        Appliances =
        [
            new() { Template = "almalinux-9-default_20240911_amd64.tar.xz", Headline = "AlmaLinux 9", Section = "system" },
            new() { Template = "alpine-3.22-default_20250617_amd64.tar.xz", Headline = "Alpine Linux 3.22", Section = "system" },
            new() { Template = "archlinux-base_20240911-1_amd64.tar.zst", Headline = "ArchLinux base", Section = "system" },
            new() { Template = "debian-13-standard_13.1-2_amd64.tar.zst", Headline = "Debian 13 (standard)", Section = "system" },
            new() { Template = "fedora-42-default_20250428_amd64.tar.xz", Headline = "Fedora 42", Section = "system" },
            new() { Template = "ubuntu-24.04-standard_24.04-2_amd64.tar.zst", Headline = "Ubuntu 24.04 (standard)", Section = "system" },
        ];
    }

    /// <summary>Two transfers in progress, for screenshots (debug action "storage" in demo mode).</summary>
    public void StartDemoTransfers()
    {
        var up = new Transfer
        {
            Name = "Win11_25H2_Italian_x64.iso", Storage = "local", Node = Node, Content = StorageFiles.Iso, Kind = Transfer.Kinds.Upload,
            Total = (long)(5.6 * (1L << 30)), Sent = (long)(2.1 * (1L << 30)),
        };
        var dl = new Transfer
        {
            Name = "ubuntu-25.10-live-server-amd64.iso", Storage = "nas", Node = Node, Content = StorageFiles.Iso, Kind = Transfer.Kinds.Url,
            Total = (long)(2.9 * (1L << 30)), Sent = (long)(1.8 * (1L << 30)),
        };
        Start(dl);
        Start(up);
    }

    /// <summary>Advances a demo transfer; true when it's complete.</summary>
    private static bool DemoStep(Transfer t)
    {
        long total = t.Total ?? 64L << 20;
        t.Sent = Math.Min(total, t.Sent + (long)((t.Kind == Transfer.Kinds.Upload ? 46 : 31) * 0.4 * (1 << 20) * (0.9 + Random.Shared.NextDouble() * 0.2)));
        t.Fraction = (double)t.Sent / total;
        return t.Sent >= total;
    }
}
