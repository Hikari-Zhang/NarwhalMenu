using System.Text.Json.Serialization;

namespace Narwhal;

internal sealed record ReadAccount(Guid Id, string Provider, string Alias, bool Paused = false,
    bool Metrics = true, bool Traffic = true)
{
    [JsonIgnore] public Credentials Vault => new($"WhaleDock/{Provider}/{Id}");
}

// Each source has its own cancellation token, cooldown, data and vault entry.
// It never receives a reference to the action journal or terminal.
internal sealed class ReadConnection(ReadAccount account, IProviderPlugin plugin)
{
    public ReadAccount Account { get; private set; } = account;
    public PluginManifest Manifest => plugin.Manifest;
    public string Label => Manifest.DisplayName + " · " + Account.Alias;
    public Snapshot? Data { get; private set; }
    public RefreshClock Clock { get; private set; } = new();
    public bool Current => Data != null && !Clock.Dim(Now);
    MonitoringSession session = new();
    public Task<Snapshot> Read(string key, CancellationToken ct) =>
        plugin.Monitor(key, ct, Account.Metrics, Account.Traffic, session);
    CancellationTokenSource? request;
    public bool Busy => request != null;
    public bool CanRefresh(DateTimeOffset now) => !Busy && !Account.Paused && now >= Clock.RetryAt;
    public void Stop(bool clear)
    {
        var old = request;
        request = null;
        old?.Cancel();
        if (!clear) return;
        session = new();
        Data = null;
        Clock = Clock.WithoutSnapshot();
    }
    public void Change(ReadAccount value)
    {
        Stop(true);
        Account = value;
    }
    public void Install(Snapshot snapshot)
    {
        var spec = plugin.Manifest;
        var options = PluginOptions.Initial(spec, false);
        options.Set(spec, "metrics.read", Account.Metrics);
        options.Set(spec, "traffic.read", Account.Traffic);
        options.Set(spec, "balance.read", false);
        Data = options.Limit(snapshot);
        Clock.Success(snapshot.Fetched);
    }
    public async void Fetch(Action changed)
    {
        if (!CanRefresh(Now)) return;
        using var token = new CancellationTokenSource();
        request = token;
        try
        {
            await Task.Yield();
            token.Token.ThrowIfCancellationRequested();
            var key = Account.Vault.Read() ?? throw new CloudError("未找到账号凭据。", true);
            var data = await Read(key, token.Token);
            if (request == token) Install(data);
        }
        catch (Exception e)
        {
            if (request == token) Clock.Fail(e as CloudError ?? new CloudError("同步失败，请检查网络或本机凭据。"), Now);
        }
        finally
        {
            if (request == token) { request = null; changed(); }
        }
    }
}

internal partial class PanelWindow
{
    internal readonly PluginRegistry Registry = new();
    readonly List<ReadConnection> accounts = [];
    internal IReadOnlyList<ReadConnection> Accounts => accounts;
    internal bool Available(string id) => id == Manifest.Id ? Options.Enabled : !Options.DisabledProviders.Contains(id);
    internal IEnumerable<ReadConnection> ActiveAccounts => accounts.Where(x =>
        !IsDemo && !x.Account.Paused && Available(x.Account.Provider));
    internal bool Multiple => ActiveAccounts.Any();
    string AccountFile => Path.Combine(Folder, "read-accounts.json");
    internal string? AccountError { get; private set; }

    void RestoreAccounts()
    {
        try
        {
            var items = LocalFiles.Read<List<ReadAccount>>(AccountFile, []);
            var restored = items.Select(a => new ReadConnection(a, Registry[a.Provider])).ToList();
            if (items.Any(a => a.Id == Guid.Empty || string.IsNullOrEmpty(a.Alias)) ||
                items.DistinctBy(a => a.Id).Count() != items.Count) throw new InvalidDataException();
            accounts.AddRange(restored);
        }
        catch { AccountError = "无法恢复账号列表，已保留原始数据。"; }
    }
    bool HasKey(string provider, string key) =>
        accounts.Any(a => a.Account.Provider == provider && a.Account.Vault.Read() == key);

    internal async Task AddAccount(string provider, string alias, string secret, CancellationToken ct, string username = "")
    {
        if (IsDemo || AccountError != null || !Available(provider))
            throw new CloudError("请先退出演示并启用插件。");
        alias = alias.Trim();
        var plugin = Registry[provider];
        var key = provider == QQGPlugin.PluginId ? QQGPlugin.Credential(username, secret) : plugin.NormalizeKey(secret);
        if (alias.Length is 0 or > 40 || alias == key || alias == secret.Trim() || accounts.Any(x => x.Account.Alias == alias))
            throw new CloudError("请填写不重复的账号别名，最多 40 个字符。");
        if (provider == Manifest.Id && Key == key || HasKey(provider, key)) throw new CloudError("已连接此密钥。");
        var entry = new ReadAccount(Guid.NewGuid(), provider, alias);
        var row = new ReadConnection(entry, plugin);
        var data = await row.Read(key, ct);
        ct.ThrowIfCancellationRequested();
        if (IsDemo || !Available(provider)) throw new CloudError("插件状态已改变。");
        row.Install(data);
        entry.Vault.Save(key);
        try { LocalFiles.Save(AccountFile, accounts.Select(x => x.Account).Append(entry).ToArray()); }
        catch { entry.Vault.Delete(); throw; }
        accounts.Add(row);
        Home();
    }
    internal void EditAccount(ReadConnection row, ReadAccount? value)
    {
        var list = accounts.Select(x => x.Account).ToList();
        int index = accounts.IndexOf(row);
        if (value != null)
        {
            list[index] = value;
            LocalFiles.Save(AccountFile, list);
            row.Change(value);
        }
        else
        {
            list.RemoveAt(index);
            // Commit the list first. A locked file must leave the credential and live session intact.
            LocalFiles.Save(AccountFile, list);
            try { row.Account.Vault.Delete(); }
            catch
            {
                list.Insert(index, row.Account);
                LocalFiles.Save(AccountFile, list);
                throw;
            }
            row.Stop(true);
            accounts.RemoveAt(index);
        }
        Home();
    }

    DateTimeOffset? ScheduleAccounts(DateTimeOffset? next, DateTimeOffset now)
    {
        foreach (var row in ActiveAccounts)
        {
            row.Clock.Seconds = Prefs.Interval;
            var due = row.Clock.Next(IsVisible, row.Busy);
            if (due <= now) row.Fetch(Schedule);
            else if (due != null && (next == null || due < next)) next = due;
            var stale = row.Clock.Fetched?.AddMinutes(10);
            if (stale > now && (next == null || stale < next)) next = stale;
        }
        return next;
    }
}
