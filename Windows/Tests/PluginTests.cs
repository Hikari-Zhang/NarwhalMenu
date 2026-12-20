using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using Narwhal;
using Xunit;

public sealed class PluginTests
{
    [Fact]
    public void SharedManifestAndRegistry()
    {
        using var api = new CloudApi();
        var registry = new PluginRegistry();
        registry.Register(api);
        var spec = registry[CloudApi.PluginId].Manifest;
        Assert.Equal("独角鲸云", spec.DisplayName);
        Assert.Equal("https://dash.fuckip.me/", spec.Website);
        using var qqg = new QQGPlugin();
        registry.Register(qqg);
        Assert.Equal("https://www.qqg.net/productList.htm", registry[QQGPlugin.PluginId].Manifest.Website);
        Assert.Null((spec with { Origins = [] }).Website);
        Assert.Null((spec with { Origins = new() { ["website"] = "file:///tmp/example" } }).Website);
        Assert.Equal(9, spec.Capabilities.Length);
        Assert.Equal("选购 VPS", Assert.Single(spec.Ui.Tabs).Title);
        Assert.Throws<InvalidDataException>(() => registry.Register(api));
        Assert.Throws<InvalidDataException>(() => (spec with { HostApi = 2 }).Validate(api.Implemented));
        Assert.Throws<InvalidDataException>(() => spec.Validate(new HashSet<string>()));
        var loop = spec.Capabilities.Select(c => c.Id == "balance.read" ? c with { Requires = ["instance.renew"] } : c);
        Assert.Throws<InvalidDataException>(() => (spec with { Capabilities = loop.ToArray() }).Validate(api.Implemented));
    }

    sealed class OfflineProvider(PluginManifest template) : IProviderPlugin
    {
        public PluginManifest Manifest { get; } = template with
        {
            Id = "test.offline", DisplayName = "离线服务商", Origins = [],
            Capabilities = [new("instances.read", "实例", "connection", null, true, false)],
            Ui = new([new("running", "离线平台", "running", "connection", ["instances.read"], false)], [])
        };
        public IReadOnlySet<string> Implemented { get; } = new HashSet<string> { "instances.read" };
        public string NormalizeKey(string input) => input;
        public Task<Snapshot> Snapshot(string key, CancellationToken token, bool includeBalance = true)
        {
            Assert.False(includeBalance);
            return Task.FromResult(Demo.Snapshot(DateTimeOffset.UtcNow));
        }
        public void Dispose() { }
    }

    [Fact]
    public async Task SecondaryTabSurvivesPrimaryDisable()
    {
        using var main = new NarwhalPlugin();
        using var other = new OfflineProvider(main.Manifest);
        var registry = new PluginRegistry();
        registry.Register(main);
        registry.Register(other);
        var options = PluginOptions.Initial(main.Manifest, true);
        options.Add(other.Manifest, other.Manifest.Ui.Tabs[0]);
        options.Normalize(main.Manifest, registry.Manifests);
        options.Enabled = false;
        var tabs = options.Visible(main.Manifest, [other.Manifest.Id]).ToList();
        Assert.Equal(new[] { "home", "test.offline/running" }, tabs.Select(t => t.Id));
        Assert.Equal(other.Manifest.Id, tabs.Last().Provider);
        var data = await registry[other.Manifest.Id].Snapshot("sample", CancellationToken.None, false);
        Assert.All(data.Instances, v => Assert.True(tabs.Last().Matches(v, DateTimeOffset.UtcNow)));
        Assert.Single(options.Visible(main.Manifest));
    }

    [Fact]
    public void LegacyAccessAndRevocation()
    {
        using var api = new CloudApi();
        var spec = api.Manifest;
        var options = PluginOptions.Initial(spec, true);
        Assert.True(options.Allows(Operation.Renew));
        options.Set(spec, "balance.read", false);
        options.Set(spec, "balance.read", true);
        Assert.False(options.Allows(Operation.Renew));
        options.Set(spec, "console.connect", false);
        Assert.False(options.Allows("console.send"));
        options.Grants.ExceptWith(PluginOptions.Writes);
        Assert.False(options.Allows(Operation.Restart));
        options.Set(spec, "metrics.read", false);
        options.Set(spec, "traffic.read", false);
        var snapshot = options.Limit(Demo.Snapshot(DateTimeOffset.Now));
        Assert.Null(snapshot.Instances[0].CpuPct);
        Assert.Null(snapshot.Instances[0].MonthlyTrafficIn);
        options.ResetConnection(spec);
        Assert.False(options.Allows("balance.read"));
        Assert.True(options.Allows("traffic.read"));
        Assert.Empty(options.Grants.Intersect(PluginOptions.Writes));
    }

    [Fact]
    public void AccountGroupsAreIndependentAndSurviveReload()
    {
        using var plugin = new NarwhalPlugin();
        var options = PluginOptions.Initial(plugin.Manifest, false);
        var first = Guid.NewGuid();
        var second = Guid.NewGuid();
        options.ToggleGroup(first);
        Assert.True(options.IsCollapsed(first));
        Assert.False(options.IsCollapsed(second));
        Assert.False(options.IsCollapsed(null));
        var copy = options.Copy();
        copy.ToggleGroup(null);
        copy.ToggleGroup(second);
        copy.ToggleGroup(first);
        Assert.True(options.IsCollapsed(first));
        var restored = JsonSerializer.Deserialize<PluginOptions>(JsonSerializer.Serialize(copy))!;
        restored.Normalize(plugin.Manifest);
        Assert.True(restored.IsCollapsed(null));
        Assert.True(restored.IsCollapsed(second));
        Assert.False(restored.IsCollapsed(first));
        Assert.Equal(options.Enabled, restored.Enabled);
        Assert.True(restored.Grants.SetEquals(options.Grants));
        var legacy = JsonSerializer.Deserialize<PluginOptions>("{}")!;
        Assert.False(legacy.IsCollapsed(null));
    }

    [Fact]
    public void StableTabsAndSavedFilters()
    {
        using var api = new CloudApi();
        var spec = api.Manifest;
        var options = PluginOptions.Initial(spec, false);
        Assert.True(options.AddFilter(spec, "临期", "due"));
        Assert.False(options.AddFilter(spec, "临期", "due"));
        Assert.False(options.AddFilter(spec, "我的 VPS", "running"));
        Assert.False(options.AddFilter(spec, "未知", "script"));
        options.Tabs.Reverse();
        options.Add(spec, spec.Ui.Tabs[0]);
        var saved = JsonSerializer.Deserialize<PluginOptions>(JsonSerializer.Serialize(options))!;
        saved.Normalize(spec);
        Assert.Equal(new[] { "我的 VPS", "临期", "选购 VPS" }, saved.Visible(spec).Select(t => t.Title));
        var now = DateTimeOffset.UtcNow;
        Assert.Single(Demo.Snapshot(now).Instances, x => saved.Tabs[0].Matches(x, now));
        saved.Enabled = false;
        Assert.DoesNotContain(saved.Visible(spec), t => t.View == "catalog");
        Assert.False(saved.Allows("instances.read"));
        saved.Enabled = true;
        saved.Tabs[1] = saved.Tabs[1] with { Hidden = true };
        Assert.True(saved.Allows("catalog.read"));
        Assert.Equal(2, saved.Visible(spec).Count());
        saved.Tabs[1] = saved.Tabs[1] with { Hidden = false };
        saved.Set(spec, "catalog.read", false);
        Assert.Equal(2, saved.Visible(spec).Count());
    }

    [Fact]
    public async Task ReadOnlySnapshotSkipsProfile()
    {
        var handler = new FakeHandler(req =>
        {
            Assert.EndsWith("/vms", req.RequestUri!.AbsolutePath);
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("""{"code":0,"data":{"page":1,"total":0,"vms":[]}}""")
            };
        });
        using var api = new CloudApi(handler);
        var data = await api.Snapshot("sample", CancellationToken.None, false);
        Assert.Null(data.Balance);
        Assert.Equal(1, handler.Count);
    }
}
