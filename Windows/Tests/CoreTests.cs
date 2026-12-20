using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using Narwhal;
using Xunit;

public class CoreTests
{
    static readonly DateTimeOffset Now = DateTimeOffset.UtcNow;
    static Instance Vm => Demo.Snapshot(Now).Instances[0];
    const string Key = "test-only";
    static HttpResponseMessage Reply(string data, int status = 200) => new((HttpStatusCode)status)
    { Content = new StringContent(data) };
    static HttpResponseMessage Ok(string data) => Reply("{\"code\":0,\"data\":" + data + "}");

    [Fact]
    public async Task PaginationAndBalance()
    {
        var ids = Enumerable.Range(0, 51).Select(_ => Guid.NewGuid()).ToArray();
        int page = 0;
        using var api = new CloudApi(new FakeHandler(req =>
        {
            Assert.Equal(HttpMethod.Get, req.Method);
            Assert.Equal("Bearer test-only", req.Headers.GetValues("Authorization").Single());
            Assert.Equal("api.fuckip.me", req.RequestUri!.Host);
            if (req.RequestUri.AbsolutePath.EndsWith("/user/me")) return Ok("""{"available_balance":1.23}""");
            Assert.Equal($"?page={++page}&page_size=20", req.RequestUri.Query);
            var rows = ids.Skip((page - 1) * 20).Take(20).Select(id => new { id, password = "never retain", cpu_pct = 2.5, ram_mb = 50, ram_used_mb = 10 });
            return Ok(JsonSerializer.Serialize(new { page, total = 51, vms = rows }));
        }));
        var data = await api.Snapshot(Key, default);
        Assert.Equal(51, data.Instances.Count);
        Assert.Equal(1.23m, data.Balance);
        Assert.Equal(20, data.Instances[0].Memory);
        Assert.Equal(2.5, data.Instances[0].CpuPct);
        Assert.DoesNotContain("never retain", data.Instances[0].ToString());
    }

    [Theory]
    [InlineData("repeat")]
    [InlineData("empty")]
    [InlineData("page")]
    [InlineData("total")]
    public async Task PartialListsRejected(string kind)
    {
        int n = 0;
        using var api = new CloudApi(new FakeHandler(_ =>
        {
            n++;
            var rows = n == 2 && kind == "empty" ? Array.Empty<Instance>() :
                new[] { n == 2 && kind != "repeat" ? Vm with { Id = Guid.NewGuid() } : Vm };
            return Ok(JsonSerializer.Serialize(new { page = kind == "page" ? 1 : n, total = kind == "total" && n == 2 ? 3 : 2, vms = rows },
                new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower }));
        }));
        await Assert.ThrowsAsync<CloudError>(() => api.Snapshot(Key, default));
        Assert.Equal(2, n);
    }

    [Theory]
    [InlineData(401, true, 0)]
    [InlineData(403, true, 0)]
    [InlineData(429, false, 60)]
    [InlineData(500, false, 0)]
    [InlineData(302, false, 0)]
    public async Task ErrorsDoNotLeakResponse(int status, bool blocked, int delay)
    {
        using var api = new CloudApi(new FakeHandler(_ => Reply("sensitive", status)));
        var error = await Assert.ThrowsAsync<CloudError>(() => api.Snapshot(Key, default));
        Assert.DoesNotContain("sensitive", error.Message);
        Assert.Equal(blocked, error.Blocked);
        Assert.Equal(delay, error.RetrySeconds);
    }
    [Theory]
    [InlineData("abcd...ef")]
    [InlineData("a\nb")]
    [InlineData("x y")]
    [InlineData("ab***")]
    public void InvalidKeys(string input) => Assert.Throws<CloudError>(() => CloudApi.Normalize(input));

    [Fact]
    public void NormalizeKey() => Assert.Equal(Key, CloudApi.Normalize(" Authorization: Bearer 'test-only' "));

    [Fact]
    public async Task PublicMarketNeverUsesKey()
    {
        using var api = new CloudApi(new FakeHandler(req =>
        {
            Assert.False(req.Headers.Contains("Authorization"));
            Assert.Equal("/api/v1/plans?sort=price_asc", req.RequestUri!.PathAndQuery);
            return Ok("""{"plans":[{"id":"73c23ff0-8957-4218-a4f2-2bfea79fff29","price_monthly":0.5,"cpu":1,"ram_mb":256,"disk_gb":3,"bandwidth_mbps":0,"monthly_traffic_gb":0,"sold_out":false,"name":"Tokyo"}],"total":1}""");
        }));
        var plan = Assert.Single(await api.Plans(default));
        Assert.True(plan.Available);
        Assert.Equal(.5m, plan.PriceMonthly);
    }

    [Fact]
    public async Task LargePublicQuotasPreserveTheEntireCatalog()
    {
        using var api = new CloudApi(new FakeHandler(_ => Ok("""
            {"total":3,"plans":[
             {"id":"00000000-0000-0000-0000-000000000001","name":"Regular","cpu":1,"ram_mb":128,"disk_gb":1,"bandwidth_mbps":500,"monthly_traffic_gb":300,"price_monthly":0.5,"sold_out":false},
             {"id":"00000000-0000-0000-0000-000000000002","name":"Traffic","cpu":1,"ram_mb":128,"disk_gb":1,"bandwidth_mbps":500,"monthly_traffic_gb":10000000000000000,"price_monthly":1,"sold_out":false},
             {"id":"00000000-0000-0000-0000-000000000003","name":"Bandwidth","cpu":1,"ram_mb":128,"disk_gb":1,"bandwidth_mbps":9999999999,"monthly_traffic_gb":300,"price_monthly":2,"sold_out":false}
            ]}
            """)));
        var plans = await api.Plans(default);
        Assert.Equal(3, plans.Length);
        var traffic = Assert.Single(new PlanFilter(Traffic: 2000).Apply(plans));
        var bandwidth = Assert.Single(new PlanFilter(Bandwidth: 2000).Apply(plans));
        Assert.Equal(10_000_000_000_000_000L, traffic.MonthlyTrafficGb);
        Assert.Equal(9_999_999_999L, bandwidth.BandwidthMbps);
    }

    [Theory]
    [InlineData("ae", "AE · 阿联酋")]
    [InlineData("AF", "AF · 阿富汗")]
    [InlineData("AQ", "AQ · 南极洲")]
    [InlineData("AT", "AT · 奥地利")]
    [InlineData("US", "US · 美国")]
    [InlineData("ZZZ", "ZZZ")]
    public void SimplifiedChineseRegionLabels(string code, string label)
    {
        var plan = Demo.Plans[0] with { MachineRegion = code };
        Assert.Equal(label, plan.RegionLabel);
    }

    [Theory]
    [InlineData("美国")]
    [InlineData("United States")]
    [InlineData("US")]
    public void RegionSearchAcceptsNamesAndCodes(string query)
    {
        var result = new PlanFilter(query, "US").Apply(Demo.Plans);
        Assert.Equal("Seattle Plus", Assert.Single(result).Name);
    }

    [Fact]
    public void FiltersAndAvailability()
    {
        var items = Demo.Plans;
        Assert.Equal(2, new PlanFilter().Apply(items).Count());
        Assert.Equal("Tokyo Mini", Assert.Single(new PlanFilter("cn2 东京", "JP", "0.50", Ram: 256).Apply(items)).Name);
        Assert.Empty(new PlanFilter(Budget: "1abc").Apply(items));
        Assert.Equal("Seattle Plus", Assert.Single(new PlanFilter(Stock: false, Traffic: 9999).Apply(items)).Name);
        Assert.Equal("Osaka Lite", Assert.Single(new PlanFilter(Stock: false, Bandwidth: 9999).Apply(items)).Name);
        Assert.Equal("Seattle Plus", new PlanFilter(Sort: 1).Apply(items).First().Name);
        Assert.False((items[0] with { RamInsufficient = true }).Available);
    }

    [Fact]
    public void ModelUnitsAndDates()
    {
        Assert.Equal(34.55, Math.Round(Vm.Traffic(1073741824)!.Value, 2));
        Assert.True(Vm.Matches("jp.example"));
        Assert.True(Vm.Due(Now));
        Assert.Equal(Vm.Expiry, (Vm with { ExpiresAt = Vm.ExpiresAt * 1000 }).Expiry);
        Assert.Null((Vm with { ExpiresAt = 0 }).Expiry);
        Assert.Null((Vm with { MonthlyTrafficIn = null }).Traffic(1));
        Assert.Equal("未知", (Vm with { Status = "new" }).Power);
    }
    [Fact]
    public void HiddenPanelAndWake()
    {
        var clock = new RefreshClock();
        Assert.Null(clock.Next(false, false));
        clock.Success(Now);
        clock.Reopen();
        Assert.Equal(Now.AddSeconds(30), clock.Next(true, false));
        Assert.Null(clock.Next(true, true));
        Assert.False(clock.Stale(Now.AddSeconds(599)));
        Assert.True(clock.Dim(Now.AddSeconds(600)));
        clock.Fail(new CloudError("failed", wait: 90), Now);
        Assert.True(clock.Dim(Now));
        clock.Reopen();
        Assert.Equal(Now.AddSeconds(90), clock.Next(true, false));
        clock.Fail(new CloudError("expired", true), Now);
        Assert.Null(clock.Next(true, false));
        clock.Success(Now.AddSeconds(100));
        Assert.False(clock.Dim(Now.AddSeconds(101)));
    }
    [Fact]
    public void ConsoleEncoding()
    {
        var uri = ConsoleChannel.Endpoint(Vm.Id, "a+&?#");
        Assert.Equal("wss", uri.Scheme);
        Assert.Contains("token=a%2B%26%3F%23&cols=80&rows=24", uri.Query);
        Assert.Equal("uptime\r", Encoding.UTF8.GetString(ConsoleChannel.Frame("uptime")));
        Assert.True(Shortcut.Valid(new string('a', 4096)));
        Assert.False(Shortcut.Valid(new string('中', 1366)));
    }
    [Theory]
    [InlineData("")]
    [InlineData("\r")]
    [InlineData("uptime\nfoo")]
    [InlineData("x\u200By")]
    [InlineData("a\u001bb")]
    public void BadCommandRejected(string line) => Assert.Throws<ArgumentException>(() => ConsoleChannel.Frame(line));

    [Fact]
    public void TranscriptFormatAndLimit()
    {
        var t = new Transcript();
        var bytes = Encoding.UTF8.GetBytes("a\rbb\r\n\u001b[32m中文\u001b[0m");
        foreach (var b in bytes) t.Append([b]);
        Assert.Equal("bb\n中文", t.Take());
        t.Append(new byte[30000].Select(_ => (byte)'x').ToArray());
        Assert.Equal(24576, t.Take()!.Count(c => c == 'x'));
        t.Clear();
        Assert.Empty(t.Take()!);
    }

    [Fact]
    public void ShortcutIsolation()
    {
        var dir = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var items = new CommandStore(dir, Vm, true);
        Assert.Contains("systemctl", items.Read()[0].Line);
        Assert.Contains("rc-service", Shortcut.Defaults(Vm with { OsImage = "Alpine" })[0].Line);
        items.Save([]);
        Assert.Empty(items.Read());
        Assert.Equal(5, new CommandStore(dir, Vm, false).Read().Count);
        Assert.Equal(5, new CommandStore(dir, Vm with { Id = Guid.NewGuid() }, true).Read().Count);
        Directory.Delete(dir, true);
    }
}

internal sealed class FakeHandler(Func<HttpRequestMessage, HttpResponseMessage> run) : HttpMessageHandler
{
    public int Count;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken token)
    {
        Count++;
        return Task.FromResult(run(req));
    }
}
