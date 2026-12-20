using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Narwhal;

public sealed record Instance
{
    public required Guid Id { get; init; }
    public Guid? UserId { get; init; }
    public string? Remark { get; init; }
    public string? MachineName { get; init; }
    public string? MachineRegion { get; init; }
    public string? MachineEntryHost { get; init; }
    public string? OsName { get; init; }
    public string? OsImage { get; init; }
    public string? Status { get; init; }
    public int? Cpu { get; init; }
    public double? CpuPct { get; init; }
    public int? RamMb { get; init; }
    public int? RamUsedMb { get; init; }
    public int? DiskGb { get; init; }
    public long? BandwidthMbps { get; init; }
    public double? MonthlyTrafficGb { get; init; }
    public double? MonthlyTrafficIn { get; init; }
    public double? MonthlyTrafficOut { get; init; }
    public double? ExpiresAt { get; init; }
    public double? MachineExpiresAt { get; init; }
    public decimal? PriceMonthly { get; init; }
    public bool? AutoRenew { get; init; }

    [JsonIgnore] public string? ExternalId { get; init; }
    [JsonIgnore] public string? RenewalPrice { get; init; }
    [JsonIgnore] public double? TrafficUsedGb { get; init; }
    [JsonIgnore] public DateTimeOffset? CpuSample { get; init; }
    [JsonIgnore] public DateTimeOffset? MemorySample { get; init; }
    [JsonIgnore] public string? MonitorNotice { get; init; }
    public string DisplayId => ExternalId ?? Id.ToString();
    public string ShortId => ExternalId ?? Id.ToString()[..8];
    public string Name => new[] { Remark, MachineName, MachineEntryHost }
        .FirstOrDefault(s => !string.IsNullOrWhiteSpace(s))?.Trim() ?? "VPS " + ShortId;
    public string Region => MachineRegion?.ToUpperInvariant() ?? "";
    public string Power => Status?.ToLowerInvariant() switch
    {
        "running" => "运行中",
        "stopped" => "已停止",
        "starting" => "启动中",
        "creating" => "创建中",
        "stopping" => "停止中",
        "restarting" => "重启中",
        "reinstalling" => "重装中",
        "error" => "异常",
        _ => "未知"
    };
    public bool Running => Power == "运行中";
    public double? Memory => RamMb > 0 && RamUsedMb >= 0 ? 100d * RamUsedMb / RamMb : null;
    public double? Traffic(double divisor) => TrafficUsedGb ?? (divisor > 0 && MonthlyTrafficIn >= 0 && MonthlyTrafficOut >= 0
        ? (MonthlyTrafficIn + MonthlyTrafficOut) / divisor : null);
    public DateTimeOffset? Expiry => Timestamp(ExpiresAt);
    public DateTimeOffset? HostExpiry => Timestamp(MachineExpiresAt);
    static DateTimeOffset? Timestamp(double? n)
    {
        if (n >= 1e12) n /= 1000;
        return n is > 0 and < 253402300800 ? DateTimeOffset.FromUnixTimeMilliseconds((long)(n.Value * 1000)) : null;
    }
    public bool Due(DateTimeOffset now) => Expiry <= now.AddHours(72);
    public int Priority(DateTimeOffset now) => Power == "异常" ? 0 : Power == "已停止" ? 1 : Due(now) ? 2 : 3;
    public bool Matches(string query) => new[] { Name, MachineName, Region, DisplayId, MachineEntryHost }
        .Any(value => value?.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase) == true);
    public bool SameTarget(Instance next) => Id == next.Id && UserId == next.UserId && Name == next.Name
        && Region == next.Region && MachineEntryHost == next.MachineEntryHost && Power == next.Power;
}

public record Snapshot(IReadOnlyList<Instance> Instances, decimal? Balance, DateTimeOffset Fetched);

public sealed record Plan
{
    public required Guid Id { get; init; }
    public required string Name { get; init; }
    public string? MachineRegion { get; init; }
    public string? MachineName { get; init; }
    public string? OwnerName { get; init; }
    public string? MachineVmType { get; init; }
    public string[]? MachineTags { get; init; }
    public required int Cpu { get; init; }
    public required int RamMb { get; init; }
    public required int DiskGb { get; init; }
    // Some published quotas exceed Int32. Only zero denotes an unlimited quota.
    public required long BandwidthMbps { get; init; }
    public required long MonthlyTrafficGb { get; init; }
    public required decimal PriceMonthly { get; init; }
    public long? CreatedAt { get; init; }
    public required bool SoldOut { get; init; }
    public bool? RamInsufficient { get; init; }
    public int? Remaining { get; init; }
    public string Region => MachineRegion?.ToUpperInvariant() ?? "";
    public bool Available => !SoldOut && RamInsufficient != true;
    public string DetailUrl => $"https://dash.fuckip.me/deploy?plan_id={Id}";
    public string RegionLabel => RegionNames.Label(Region);
    public string SearchText => string.Join(" ", Name, MachineName, OwnerName, RegionLabel, RegionNames.SearchAliases(Region), MachineVmType,
        Id, string.Join(" ", MachineTags ?? []));
}

public record PlanFilter(string Query = "", string Region = "", string Budget = "", bool Stock = true,
    int Cpu = 0, int Ram = 0, int Disk = 0, int Bandwidth = 0, int Traffic = 0, int Sort = 0)
{
    public decimal? Ceiling => decimal.TryParse(Budget.Trim(), NumberStyles.AllowDecimalPoint,
        CultureInfo.InvariantCulture, out var value) ? value : null;
    public bool Invalid => !string.IsNullOrWhiteSpace(Budget) && Ceiling == null;
    public IEnumerable<Plan> Apply(IEnumerable<Plan> plans)
    {
        if (Invalid) return [];
        var words = Query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        var max = Ceiling;
        var results = plans.Where(p => (!Stock || p.Available) && (Region == "" || Region == p.Region)
            && (max == null || p.PriceMonthly <= max) && p.Cpu >= Cpu && p.RamMb >= Ram && p.DiskGb >= Disk
            && (p.BandwidthMbps == 0 || p.BandwidthMbps >= Bandwidth)
            && (p.MonthlyTrafficGb == 0 || p.MonthlyTrafficGb >= Traffic)
            && words.All(w => p.SearchText.Contains(w, StringComparison.OrdinalIgnoreCase)));
        return Sort switch
        {
            1 => results.OrderByDescending(p => p.PriceMonthly),
            2 => results.OrderByDescending(p => p.CreatedAt ?? 0),
            _ => results.OrderBy(p => p.PriceMonthly)
        };
    }
}

public static class Demo
{
    public static Snapshot Snapshot(DateTimeOffset now) => new([
        new Instance { Id = Guid.Parse("f0419da0-3696-4a19-abc3-2dc8fa9ce722"), Remark = "Tokyo Lab",
            MachineRegion = "JP", Status = "running", Cpu = 1, CpuPct = 12.4, RamMb = 512, RamUsedMb = 188,
            MonthlyTrafficGb = 200, MonthlyTrafficIn = 22924378112, MonthlyTrafficOut = 14173392076,
            ExpiresAt = now.AddDays(2).ToUnixTimeSeconds(), PriceMonthly = .50m, AutoRenew = false,
            DiskGb = 8, BandwidthMbps = 500, OsName = "Debian 12", MachineEntryHost = "jp.example.com" },
        new Instance { Id = Guid.Parse("cc3a619b-3696-4a19-abc3-2dc8fa9ce722"), Remark = "Seattle Edge",
            MachineRegion = "US", Status = "running", Cpu = 2, CpuPct = 4, RamMb = 1024, RamUsedMb = 628,
            MonthlyTrafficGb = 500, MonthlyTrafficIn = 128849018880, MonthlyTrafficOut = 67108864000,
            ExpiresAt = now.AddDays(45).ToUnixTimeSeconds(), PriceMonthly = 1.25m, AutoRenew = true,
            DiskGb = 16, BandwidthMbps = 1000, OsName = "Alpine Linux", MachineEntryHost = "us.example.com" }
    ], 12.50m, now);

    public static Plan[] Plans { get; } = [
        new Plan { Id = new Guid(1,0,0,new byte[8]), Name = "Tokyo Mini", MachineRegion = "JP", MachineName = "东京 · 01",
            OwnerName = "Demo", MachineTags = ["东京","CN2"], Cpu = 1, RamMb = 256, DiskGb = 5, BandwidthMbps = 500,
            MonthlyTrafficGb = 300, PriceMonthly = .50m, Remaining = 3, SoldOut = false },
        new Plan { Id = new Guid(2,0,0,new byte[8]), Name = "Seattle Plus", MachineRegion = "US", MachineName = "西雅图 · 02",
            OwnerName = "Demo", Cpu = 2, RamMb = 1024, DiskGb = 20, BandwidthMbps = 1000,
            MonthlyTrafficGb = 0, PriceMonthly = 1.25m, Remaining = 0, SoldOut = false },
        new Plan { Id = new Guid(3,0,0,new byte[8]), Name = "Osaka Lite", MachineRegion = "JP", MachineName = "大阪 · 03",
            OwnerName = "Demo", Cpu = 1, RamMb = 128, DiskGb = 2, BandwidthMbps = 0,
            MonthlyTrafficGb = 100, PriceMonthly = .30m, Remaining = 0, SoldOut = true }
    ];
}
