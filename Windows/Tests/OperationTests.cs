using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using Narwhal;
using Xunit;

public class OperationTests : IDisposable
{
    readonly string directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
    readonly CloudApi api;
    Instance vm = Demo.Snapshot(DateTimeOffset.UtcNow).Instances[0];
    decimal balance = 1;
    int posts;
    int result = 200;
    string Journal => Path.Combine(directory, "pending.json");
    Operations Service => new(api, Journal);
    public OperationTests()
    {
        api = new CloudApi(new FakeHandler(req =>
        {
            if (req.Method == HttpMethod.Post)
            {
                posts++;
                Assert.Null(req.Content);
                if (result == 0) throw new HttpRequestException();
                return new HttpResponseMessage((HttpStatusCode)result) { Content = new StringContent("""{"code":0}""") };
            }
            object value = req.RequestUri!.AbsolutePath.EndsWith("/user/me") ? new { available_balance = balance } : vm;
            var json = JsonSerializer.Serialize(new { code = 0, data = value }, new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower });
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(json) };
        }));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(500)]
    [InlineData(200)]
    public async Task UnknownAndAcceptedStayLockedAcrossRelaunch(int status)
    {
        result = status;
        var flow = await Service.Inspect(vm, Operation.Renew, "fake", default);
        await Service.Confirm(flow, "fake", default, () => Assert.True(File.Exists(Journal)));
        var next = Service;
        Assert.Null(next.Reconcile([vm]));
        Assert.Equal(status == 200, next.Find(vm)!.Accepted);
        Assert.DoesNotContain("fake", File.ReadAllText(Journal));
        await Assert.ThrowsAsync<CloudError>(() => next.Confirm(flow, "fake", default, () => { }));
        Assert.Equal(1, posts);
        Assert.NotNull(next.Reconcile([vm with { ExpiresAt = vm.ExpiresAt + 3600 }]));
        Assert.Null(next.Find(vm));
    }

    [Fact]
    public async Task RestartRequiresBothStates()
    {
        var service = Service;
        var review = await service.Inspect(vm, Operation.Restart, "fake", default);
        await service.Confirm(review, "fake", default, () => { });
        Assert.Null(service.Reconcile([vm]));
        Assert.Null(service.Reconcile([vm with { Status = "restarting" }]));
        Assert.True(service.Find(vm)!.SawRestart);
        Assert.NotNull(Service.Reconcile([vm]));
        Assert.Equal(1, posts);
    }

    [Theory]
    [InlineData("balance")]
    [InlineData("id")]
    [InlineData("owner")]
    [InlineData("price")]
    [InlineData("power")]
    [InlineData("expiry")]
    [InlineData("auto")]
    [InlineData("host")]
    [InlineData("limit")]
    [InlineData("storage")]
    public async Task ChangesOrBrokenStorageBlockWrites(string field)
    {
        var service = Service;
        var flow = await service.Inspect(vm, Operation.Renew, "fake", default);
        if (field == "balance") balance = .7m;
        if (field == "storage") { Directory.CreateDirectory(directory); File.WriteAllText(Journal, "{broken"); }
        vm = field switch
        {
            "id" => vm with { Id = Guid.NewGuid() },
            "owner" => vm with { UserId = Guid.NewGuid() },
            "price" => vm with { PriceMonthly = .45m },
            "power" => vm with { Status = "stopped" },
            "expiry" => vm with { ExpiresAt = vm.ExpiresAt + 100 },
            "auto" => vm with { AutoRenew = true },
            "host" => vm with { MachineEntryHost = "other" },
            "limit" => vm with { MachineExpiresAt = vm.ExpiresAt },
            _ => vm
        };
        await Assert.ThrowsAsync<CloudError>(() => service.Confirm(flow, "fake", default, () => { }));
        Assert.Equal(0, posts);
    }
    [Fact]
    public async Task NoWritesBeforeConfirmationOrAfterCancellation()
    {
        var service = Service;
        var flow = await service.Inspect(vm, Operation.Renew, "fake", default);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.Confirm(flow, "fake", new(true), () => { }));
        Assert.Equal(0, posts);
        Assert.False(File.Exists(Journal));
    }
    [Fact]
    public async Task DefinitiveRejectionClearsLock()
    {
        result = 403;
        var service = Service;
        var review = await service.Inspect(vm, Operation.Restart, "fake", default);
        var error = await Assert.ThrowsAsync<CloudError>(() => service.Confirm(review, "fake", default, () => { }));
        Assert.True(error.Blocked);
        Assert.Null(service.Find(vm));
        Assert.Equal(1, posts);
    }
    [Fact]
    public void CheckEligibility()
    {
        var flow = new Review(vm, Operation.Renew, 0);
        Assert.NotNull(flow.Problem());
        Assert.NotNull((flow with { Vm = vm with { Status = "stopped" }, Kind = Operation.Restart }).Problem());
        Assert.NotNull((flow with { Vm = vm with { MachineExpiresAt = vm.ExpiresAt }, Balance = 2 }).Problem());
        Assert.NotNull((flow with { Vm = vm with { PriceMonthly = null }, Balance = 2 }).Problem());
    }
    public void Dispose()
    {
        api.Dispose();
        if (Directory.Exists(directory)) Directory.Delete(directory, true);
    }
}
