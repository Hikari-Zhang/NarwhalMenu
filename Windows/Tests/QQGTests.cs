using System.Net;
using System.Net.Http;
using System.Text.Json;
using Narwhal;
using Xunit;

public class QQGTests
{
    const string Key = "u@example.test\ntest-token";
    static HttpResponseMessage Reply(string data, int status = 200) =>
        new(HttpStatusCode.OK) { Content = new StringContent("{\"status\":" + status + ",\"data\":" + data + "}") };

    internal static HttpResponseMessage Serve(HttpRequestMessage request)
    {
        Assert.Equal("www.qqg.net", request.RequestUri!.Host);
        Assert.Equal("https", request.RequestUri.Scheme);
        var path = request.RequestUri.PathAndQuery;
        if (path == "/api/v1/auth")
        {
            Assert.Null(request.Headers.Authorization);
            Assert.Equal(HttpMethod.Post, request.Method);
            return Reply("""{"jwt":"session"}""");
        }
        Assert.Null(request.Content);
        Assert.Equal(HttpMethod.Get, request.Method);
        Assert.Equal("Bearer session", request.Headers.Authorization?.ToString());
        return Reply(path switch
        {
            "/console/v1/host?page=1&limit=20" =>
                """{"count":"1","list":[{"id":"734","product_name":"vm","module":"mf_cloud","status":"Active","renew_amount":"3.60","billing_cycle":"年","due_time":1900000000}]}""",
            "/console/v1/mf_cloud/734/part" => """{"ip":"192.0.2.1","power_status":"on","data_center":{"iso":"us"}}""",
            "/console/v1/mf_cloud/734/flow" => """{"total_num":500,"used_num":"1.25"}""",
            "/console/v1/mf_cloud/734/chart?type=cpu" => """{"list":[{"time":32,"value":"9.5"},{"time":31,"value":14}]}""",
            "/console/v1/mf_cloud/734/chart?type=memory" =>
                """{"list":[{"time":30,"total":1073741824,"used":"268435456"},{"time":33,"used":-1,"total":0}]}""",
            _ => throw new InvalidOperationException("Unexpected path")
        });
    }

    [Fact]
    public async Task FullUnsignedHostIdsPreserveIdentityAndRequestPaths()
    {
        using var api = new QQGPlugin(new FakeHandler(req => req.RequestUri!.AbsolutePath switch
        {
            "/api/v1/auth" => Serve(req),
            "/console/v1/host" => Reply("""
                {"count":2,"list":[{"id":2147483648,"status":"Suspended"},
                {"id":"4294967295","module":"mf_cloud","status":"Active"}]}
                """),
            "/console/v1/mf_cloud/4294967295/part" => Reply("""{"power_status":"on"}"""),
            _ => throw new InvalidOperationException("Unexpected path")
        }));
        var data = await api.Monitor(Key, default, false, false, new());
        Assert.Equal(2, data.Instances.Count);
        var active = Assert.Single(data.Instances, vm => vm.Running);
        Assert.Equal("4294967295", active.DisplayId);
        Assert.Equal(Guid.Parse("71716700-0000-4000-8000-0000ffffffff"), active.Id);
        Assert.Contains(data.Instances, vm => vm.DisplayId == "2147483648");
    }

    [Theory]
    [InlineData("0")]
    [InlineData("-1")]
    [InlineData("1.5")]
    [InlineData("4294967296")]
    public async Task InvalidHostIdRejectsSnapshot(string id)
    {
        using var api = new QQGPlugin(new FakeHandler(req => req.Method == HttpMethod.Post
            ? Serve(req) : Reply("{\"count\":1,\"list\":[{\"id\":" + id + "}]}")));
        await Assert.ThrowsAsync<CloudError>(() => api.Snapshot(Key, default));
    }

    [Fact]
    public async Task ReadSessionHonorsMonitoringPreferences()
    {
        var http = new FakeHandler(Serve);
        using var api = new QQGPlugin(http);
        Assert.Throws<CloudError>(() => api.NormalizeKey("single-key"));
        var session = new MonitoringSession();
        var data = await api.Monitor(Key, default, true, true, session);
        var vm = Assert.Single(data.Instances);
        Assert.Equal("734", vm.DisplayId);
        Assert.Equal("US", vm.Region);
        Assert.True(vm.Matches("734"));
        Assert.True(vm.Running);
        Assert.Equal("$3.60/年", vm.RenewalPrice);
        Assert.Null(vm.PriceMonthly);
        Assert.Equal(9.5, vm.CpuPct);
        Assert.Equal(25, vm.Memory);
        Assert.Equal(30, vm.MemorySample?.ToUnixTimeSeconds());
        Assert.Equal(1.25, vm.Traffic(1e9));
        var limited = Assert.Single((await api.Monitor(Key, default, false, false, session)).Instances);
        Assert.Null(limited.MemorySample);
        Assert.Null(limited.TrafficUsedGb);
        Assert.Equal(vm.Id, limited.Id);
        Assert.Equal(8, http.Count);
    }

    [Theory]
    [InlineData(401)]
    [InlineData(403)]
    [InlineData(429)]
    public async Task BusinessFailureOnHttpSuccess(int code)
    {
        using var api = new QQGPlugin(new FakeHandler(req => req.Method == HttpMethod.Post ? Serve(req) : Reply("{}", code)));
        var error = await Assert.ThrowsAsync<CloudError>(() => api.Snapshot(Key, default));
        Assert.Equal(code != 429, error.Blocked);
        Assert.Equal(code == 429 ? 60 : 0, error.RetrySeconds);
    }

    [Fact]
    public async Task StaleSessionRetriesOnce()
    {
        var session = new MonitoringSession();
        using var good = new QQGPlugin(new FakeHandler(Serve));
        await good.Monitor(Key, default, false, false, session);
        var http = new FakeHandler(req => req.Method == HttpMethod.Post ? Serve(req) : Reply("{}", 401));
        using var failed = new QQGPlugin(http);
        await Assert.ThrowsAsync<CloudError>(() => failed.Monitor(Key, default, false, false, session));
        Assert.Equal(3, http.Count);
    }

    [Fact]
    public async Task PartialFailureKeepsOtherMetrics()
    {
        using var api = new QQGPlugin(new FakeHandler(req => req.RequestUri!.Query == "?type=memory"
            ? Reply("{}", 500) : Serve(req)));
        var data = await api.Snapshot(Key, default);
        var vm = Assert.Single(data.Instances);
        Assert.NotNull(vm.MonitorNotice);
        Assert.Null(vm.Memory);
        Assert.Equal(9.5, vm.CpuPct);
        Assert.Null(data.Balance);
    }

    [Fact]
    public void StandaloneTabAndCapabilities()
    {
        using var main = new NarwhalPlugin();
        using var api = new QQGPlugin();
        var registry = new PluginRegistry();
        registry.Register(main);
        registry.Register(api);
        Assert.Empty(api.Manifest.Ui.Actions);
        Assert.Empty(api.Implemented.Intersect(PluginOptions.Writes));
        var options = PluginOptions.Initial(main.Manifest, false);
        options.Enabled = false;
        options.Add(api.Manifest, Assert.Single(api.Manifest.Ui.Tabs));
        options.Normalize(main.Manifest, registry.Manifests);
        Assert.Equal(new[] { "我的 VPS", "QQG 实例" },
            options.Visible(main.Manifest, [QQGPlugin.PluginId]).Select(t => t.Title));
        options.DisabledProviders.Add(QQGPlugin.PluginId);
        Assert.Contains(QQGPlugin.PluginId, JsonSerializer.Deserialize<PluginOptions>(JsonSerializer.Serialize(options))!.DisabledProviders);
    }
}
