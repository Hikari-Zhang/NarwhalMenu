using System.Text.Json;

namespace Narwhal;

public interface IProviderPlugin : IDisposable
{
    PluginManifest Manifest { get; }
    IReadOnlySet<string> Implemented { get; }
    string NormalizeKey(string input);
    Task<Snapshot> Snapshot(string key, CancellationToken token, bool includeBalance = true);
    Task<Snapshot> Monitor(string key, CancellationToken token, bool metrics, bool traffic, MonitoringSession session) =>
        Snapshot(key, token, false);
    Task<Instance> Detail(Guid id, string key, CancellationToken token) => throw new NotSupportedException();
    Task<decimal?> Balance(string key, CancellationToken token) => throw new NotSupportedException();
    Task Submit(Guid id, Operation kind, string key) => throw new NotSupportedException();
    Task<Plan[]> Plans(CancellationToken token) => throw new NotSupportedException();
    ConsoleChannel CreateChannel() => throw new NotSupportedException();
}

public record Capability(string Id, string Title, string Scope, string[]? Requires, bool Default, bool Anonymous);
public record TabSpec(string Id, string Title, string View, string Scope, string[] Requires, bool DefaultVisible);
public record PluginUI(TabSpec[] Tabs, string[] Actions);
public record PluginManifest(string Id, string DisplayName, string Version, string Runtime, string Kind, int HostApi,
    int SchemaVersion, string[] Platforms, Capability[] Capabilities, PluginUI Ui, Dictionary<string,string> Origins)
{
    [System.Text.Json.Serialization.JsonIgnore]
    public string? Website => Origins.TryGetValue("website", out var value) &&
        Uri.TryCreate(value, UriKind.Absolute, out var url) && url.Scheme == Uri.UriSchemeHttps &&
        url.Host.Length > 0 && url.UserInfo.Length == 0 ? url.AbsoluteUri : null;

    public static PluginManifest Read(string resource)
    {
        using var stream = typeof(PluginManifest).Assembly.GetManifestResourceStream("Plugins." + resource)
            ?? throw new InvalidDataException(resource);
        return JsonSerializer.Deserialize<PluginManifest>(stream, JsonSerializerOptions.Web)
            ?? throw new InvalidDataException(resource);
    }

    public HashSet<string> Resolve(IEnumerable<string> grants)
    {
        var allowed = grants.ToHashSet();
        var result = new HashSet<string>();
        int count;
        do
        {
            count = result.Count;
            foreach (var c in Capabilities)
                if (allowed.Contains(c.Id) && (c.Requires ?? []).All(result.Contains)) result.Add(c.Id);
        } while (count != result.Count);
        return result;
    }

    public void Validate(IReadOnlySet<string> implemented)
    {
        var ids = Capabilities.Select(c => c.Id).ToHashSet();
        if (Runtime != "builtin" || Kind != "provider" || HostApi != 1 || SchemaVersion != 1 ||
            string.IsNullOrWhiteSpace(Id) || Id.Contains('/') || string.IsNullOrWhiteSpace(DisplayName) ||
            !Platforms.Contains("windows") || !ids.Contains("instances.read") || ids.Count != Capabilities.Length ||
            !ids.IsSubsetOf(implemented) || !Resolve(ids).SetEquals(ids) || !Ui.Actions.All(ids.Contains) ||
            Ui.Tabs.DistinctBy(t => t.Id).Count() != Ui.Tabs.Length)
            throw new InvalidDataException("插件清单或功能依赖无效。");
        foreach (var t in Ui.Tabs)
        {
            var valid = t.View == "catalog"
                ? Id == NarwhalPlugin.PluginId && t.Scope == "plugin" && t.Requires.SequenceEqual(["catalog.read"])
                  && Capabilities.Any(c => c.Id == "catalog.read" && c.Scope == "plugin" && c.Anonymous)
                : t.Scope == "connection" && t.Requires.SequenceEqual(["instances.read"])
                  && (t.View == "instances" || PluginOptions.Filters.Contains(t.View));
            if (!valid || Id == "saved" || string.IsNullOrWhiteSpace(t.Id) || t.Id.Contains('/')
                || string.IsNullOrWhiteSpace(t.Title) || t.Title == PanelTab.Home.Title)
                throw new InvalidDataException("不支持的页签。");
        }
    }
}

public sealed class PluginRegistry
{
    readonly Dictionary<string,IProviderPlugin> providers = [];
    public void Register(IProviderPlugin provider)
    {
        var spec = provider.Manifest;
        spec.Validate(provider.Implemented);
        if (!providers.TryAdd(spec.Id, provider)) throw new InvalidDataException("插件 ID 重复。");
    }
    public IProviderPlugin this[string id] => providers[id];
    public IEnumerable<PluginManifest> Manifests => providers.Values.Select(p => p.Manifest).OrderBy(m => m.Id);
}

public record PanelTab(string Id, string Title, string View, bool Hidden = false)
{
    public static readonly PanelTab Home = new("home", "我的 VPS", "instances");
    [System.Text.Json.Serialization.JsonIgnore]
    public bool Custom => Id.StartsWith("saved/", StringComparison.Ordinal);
    [System.Text.Json.Serialization.JsonIgnore]
    public string? Provider => Custom || Id == Home.Id ? null : Id.Split('/')[0];
    public bool Matches(Instance vm, DateTimeOffset now) => View switch
    {
        "due" => vm.Expiry >= now && vm.Expiry <= now.AddDays(7),
        "running" => vm.Running,
        "stopped" => vm.Power == "已停止",
        _ => true
    };
}

public sealed class PluginOptions
{
    public static readonly string[] Writes = ["instance.renew", "instance.restart", "console.connect", "console.send"];
    public static readonly string[] Filters = ["due", "running", "stopped"];
    public bool Enabled { get; set; } = true;
    public HashSet<string> DisabledProviders { get; set; } = [];
    public HashSet<Guid> CollapsedAccounts { get; set; } = [];
    // Guid.Empty is reserved for the primary connection. Saved accounts have non-empty IDs.
    public bool IsCollapsed(Guid? id) => CollapsedAccounts.Contains(id ?? Guid.Empty);
    public void ToggleGroup(Guid? id)
    {
        var key = id ?? Guid.Empty;
        if (!CollapsedAccounts.Add(key)) CollapsedAccounts.Remove(key);
    }
    public HashSet<string> Grants { get; set; } = [];
    public List<PanelTab> Tabs { get; set; } = [];
    public HashSet<string> HiddenFields { get; set; } = [];
    public PluginOptions Copy() => new()
    {
        Enabled = Enabled, DisabledProviders = [.. DisabledProviders], CollapsedAccounts = [.. CollapsedAccounts],
        Grants = [.. Grants], Tabs = [.. Tabs], HiddenFields = [.. HiddenFields]
    };
    public static PluginOptions Initial(PluginManifest spec, bool legacy)
    {
        var result = new PluginOptions();
        foreach (var t in spec.Ui.Tabs.Where(t => t.DefaultVisible)) result.Add(spec, t);
        result.Grants = spec.Resolve(spec.Capabilities.Where(c => c.Default || c.Id == "instances.read" ||
            legacy && (c.Id == "balance.read" || Writes.Contains(c.Id))).Select(c => c.Id));
        return result;
    }
    public void ResetConnection(PluginManifest spec)
    {
        var global = spec.Capabilities.Where(c => c.Scope == "plugin").Select(c => c.Id).ToHashSet();
        Grants = [.. Initial(spec, false).Grants.Except(global), .. Grants.Intersect(global)];
    }
    public bool Allows(string id) => Enabled && Grants.Contains(id);
    public bool Allows(Operation action) => Allows(action == Operation.Renew ? "instance.renew" : "instance.restart");
    public void Set(PluginManifest spec, string id, bool value)
    {
        if (id == "instances.read") return;
        if (value) Grants.Add(id); else Grants.Remove(id);
        Grants = spec.Resolve(Grants);
    }
    public bool AddFilter(PluginManifest spec, string input, string view)
    {
        var name = input.Trim();
        if (!Filters.Contains(view) || name.Length is 0 or > 16 || name == PanelTab.Home.Title ||
            Tabs.Any(t => t.Title == name) || spec.Ui.Tabs.Any(t => t.Title == name)) return false;
        Tabs.Add(new("saved/" + Guid.NewGuid(), name, view));
        return true;
    }
    public void Add(PluginManifest spec, TabSpec t)
    {
        var key = spec.Id + "/" + t.Id;
        if (Tabs.All(x => x.Id != key)) Tabs.Add(new(key, t.Title, t.View));
    }
    public void Normalize(PluginManifest spec, IEnumerable<PluginManifest>? providers = null)
    {
        DisabledProviders ??= [];
        CollapsedAccounts ??= [];
        Grants.Add("instances.read");
        Grants = spec.Resolve(Grants);
        var saved = Tabs;
        Tabs = [];
        foreach (var item in saved.DistinctBy(t => t.Id))
        {
            if (item.Custom)
            {
                if (Filters.Contains(item.View) && item.Title.Length is > 0 and <= 16 && item.Title != PanelTab.Home.Title)
                    Tabs.Add(item);
            }
            else if ((providers ?? [spec]).FirstOrDefault(x => x.Id == item.Provider) is { } owner &&
                owner.Ui.Tabs.FirstOrDefault(x => owner.Id + "/" + x.Id == item.Id) is { } t)
                Tabs.Add(new(item.Id, t.Title, t.View, item.Hidden));
        }
    }
    public IEnumerable<PanelTab> Visible(PluginManifest spec, IEnumerable<string>? connected = null) =>
        Tabs.Where(t => !t.Hidden && (t.Custom || (t.View == "catalog"
            ? Enabled && spec.Ui.Tabs.Any(x => spec.Id + "/" + x.Id == t.Id && x.Requires.All(Allows))
            : connected?.Contains(t.Provider) == true))).Prepend(PanelTab.Home);
    public Snapshot Limit(Snapshot data) => new(data.Instances.Select(v => v with
    {
        CpuSample = Allows("metrics.read") ? v.CpuSample : null,
        MemorySample = Allows("metrics.read") ? v.MemorySample : null,
        TrafficUsedGb = Allows("traffic.read") ? v.TrafficUsedGb : null,
        CpuPct = Allows("metrics.read") ? v.CpuPct : null,
        RamUsedMb = Allows("metrics.read") ? v.RamUsedMb : null,
        MonthlyTrafficGb = Allows("traffic.read") ? v.MonthlyTrafficGb : null,
        MonthlyTrafficIn = Allows("traffic.read") ? v.MonthlyTrafficIn : null,
        MonthlyTrafficOut = Allows("traffic.read") ? v.MonthlyTrafficOut : null
    }).ToList(), Allows("balance.read") ? data.Balance : null, data.Fetched);
}
