using System.Globalization;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Narwhal;

// Each read-only account owns one session. The JWT never enters preferences or the vault.
public sealed class MonitoringSession
{
    internal sealed record Ticket(string Digest, string Token, DateTimeOffset Until);
    internal volatile Ticket? Cached;
}

public sealed class QQGPlugin : IProviderPlugin
{
    public const string PluginId = "net.qqg.cloud";
    const string Origin = "https://www.qqg.net";
    static readonly PluginManifest BuiltIn = PluginManifest.Read("qqg.manifest.json");
    public PluginManifest Manifest => BuiltIn.Id == PluginId && BuiltIn.Origins["api"] == Origin &&
        BuiltIn.Origins["website"] == Origin + "/productList.htm" ? BuiltIn : throw new InvalidDataException("QQG 清单无效。");
    public IReadOnlySet<string> Implemented { get; } = new HashSet<string> { "instances.read", "metrics.read", "traffic.read" };
    readonly HttpClient client;
    public QQGPlugin(HttpMessageHandler? handler = null)
    {
        client = new(handler ?? new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false, MaxConnectionsPerServer = 4 })
        {
            Timeout = TimeSpan.FromSeconds(25), BaseAddress = new Uri(Origin)
        };
    }
    public void Dispose() => client.Dispose();

    static CloudError CredentialsError() => new("请核对 QQG 注册邮箱或手机号及 API Token。", true, rejected: true);
    public static string Credential(string username, string token)
    {
        username = username.Trim();
        token = token.Trim();
        if (username.Length == 0 || username.Any(char.IsWhiteSpace) || token.Length == 0 ||
            token.Any(c => c is < '!' or > '~') || username.Length + token.Length >= 1280) throw CredentialsError();
        return username + "\n" + token;
    }
    public string NormalizeKey(string input) => input.Split('\n') is [var name, var token]
        ? Credential(name, token) : throw CredentialsError();

    static JsonElement Field(JsonElement obj, string field) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(field, out var item) ? item : default;
    static string? Text(JsonElement obj, string field) =>
        Field(obj, field) is { ValueKind: JsonValueKind.String } item && item.GetString()?.Trim() is { Length: > 0 } s ? s : null;
    static double? Number(JsonElement obj, string field)
    {
        var item = Field(obj, field);
        return item.ValueKind is JsonValueKind.Number or JsonValueKind.String &&
            double.TryParse(item.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var n)
            && double.IsFinite(n) && n >= 0 ? n : null;
    }
    static int? Integer(JsonElement obj, string field) =>
        Number(obj, field) is double n && n <= int.MaxValue && Math.Truncate(n) == n ? (int)n : null;

    sealed class Expired : Exception;
    async Task<JsonElement> Request(string path, CancellationToken ct, string? jwt = null, string[]? login = null)
    {
        using var request = new HttpRequestMessage(login == null ? HttpMethod.Get : HttpMethod.Post, path);
        request.Headers.Accept.Add(new("application/json"));
        if (login != null) request.Content = JsonContent.Create(new { username = login[0], password = login[1] });
        else request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", jwt);
        try
        {
            using var response = await client.SendAsync(request, ct).ConfigureAwait(false);
            int http = (int)response.StatusCode;
            var obj = http == 200 ? await response.Content.ReadFromJsonAsync<JsonElement>(ct).ConfigureAwait(false) : default;
            int code = http == 200 ? Integer(obj, "status") ?? throw CloudError.Invalid() : http;
            switch (code)
            {
                case 401 when login == null: throw new Expired();
                case 401:
                case 400 when login != null: throw CredentialsError();
                case 403: throw new CloudError("QQG 拒绝访问，请检查账号权限与 IP 白名单。", true);
                case 429:
                    int wait = (int)Math.Clamp(response.Headers.RetryAfter?.Delta?.TotalSeconds ?? 60, 60, 86400);
                    throw new CloudError($"QQG 限流，请至少等待 {wait} 秒。", wait: wait);
                case 200:
                    var data = Field(obj, "data");
                    return data.ValueKind == JsonValueKind.Object ? data : throw CloudError.Invalid();
                default: throw new CloudError($"QQG 请求失败，错误码 {code}。");
            }
        }
        catch (JsonException) { throw CloudError.Invalid(); }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested) { throw new CloudError("QQG 请求超时。"); }
        catch (HttpRequestException) { throw new CloudError("无法连接 QQG，请检查网络。"); }
    }
    public Task<Snapshot> Snapshot(string key, CancellationToken token, bool includeBalance = true) =>
        Monitor(key, token, true, true, new());

    public async Task<Snapshot> Monitor(string key, CancellationToken token, bool metrics, bool traffic, MonitoringSession session)
    {
        var normalized = NormalizeKey(key);
        var digest = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalized)));
        if (session.Cached is { } current && current.Digest == digest && current.Until > DateTimeOffset.UtcNow)
        {
            try { return await Fetch(current.Token, token, metrics, traffic).ConfigureAwait(false); }
            catch (Expired) { session.Cached = null; }
        }
        var auth = await Request("/api/v1/auth", token, login: normalized.Split('\n')).ConfigureAwait(false);
        var jwt = Text(auth, "jwt") ?? throw CloudError.Invalid();
        if (jwt.Any(c => c is < '!' or > '~')) throw CloudError.Invalid();
        try
        {
            var snapshot = await Fetch(jwt, token, metrics, traffic).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            session.Cached = new(digest, jwt, DateTimeOffset.UtcNow.AddMinutes(20));
            return snapshot;
        }
        catch (Expired) { throw CredentialsError(); }
    }

    async Task<Snapshot> Fetch(string jwt, CancellationToken ct, bool metrics, bool traffic)
    {
        var hosts = new Dictionary<uint, JsonElement>();
        int? total = null;
        for (int page = 1; ; ++page)
        {
            var data = await Request($"/console/v1/host?page={page}&limit=20", ct, jwt).ConfigureAwait(false);
            var list = Field(data, "list");
            var count = Integer(data, "count") ?? throw CloudError.Incomplete();
            total ??= count;
            if (total != count || list.ValueKind != JsonValueKind.Array) throw CloudError.Incomplete();
            foreach (var host in list.EnumerateArray())
            {
                if (!uint.TryParse(Field(host, "id").ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var id)
                    || id == 0 || !hosts.TryAdd(id, host)) throw CloudError.Incomplete();
            }
            if (hosts.Count == count) break;
            if (hosts.Count > count || list.GetArrayLength() == 0) throw CloudError.Incomplete();
        }
        var rows = new List<Instance>();
        foreach (var (id, host) in hosts)
        {
            ct.ThrowIfCancellationRequested();
            bool cloud = Text(host, "module") == "mf_cloud";
            bool active = cloud && Text(host, "status")?.ToLowerInvariant() == "active";
            bool partial = false;
            async Task<JsonElement> Optional(string path, bool enabled)
            {
                if (!active || !enabled) return default;
                try { return await Request($"/console/v1/mf_cloud/{id}/{path}", ct, jwt).ConfigureAwait(false); }
                catch (CloudError e) when (!e.Blocked && e.RetrySeconds == 0) { partial = true; return default; }
            }
            var data = await Task.WhenAll(Optional("part", true), Optional("flow", traffic),
                Optional("chart?type=cpu", metrics), Optional("chart?type=memory", metrics)).ConfigureAwait(false);
            rows.Add(Map(id, host, data[0], data[1], data[2], data[3],
                !cloud ? "此产品仅提供基础信息" : partial ? "部分监控数据暂不可用" : null));
        }
        return new(rows, null, DateTimeOffset.UtcNow);
    }

    sealed record Sample(DateTimeOffset Time, double Value, double Total);
    static Sample? Latest(JsonElement data, bool memory)
    {
        var list = Field(data, "list");
        if (list.ValueKind != JsonValueKind.Array) return null;
        var ceiling = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 60;
        Sample? best = null;
        foreach (var row in list.EnumerateArray())
        {
            if (Number(row, "time") is not double t || t <= (best?.Time.ToUnixTimeSeconds() ?? 0) || t > ceiling ||
                Number(row, memory ? "used" : "value") is not double value) continue;
            var total = memory ? Number(row, "total") ?? 0 : 100;
            if (total <= 0 || value > total) continue;
            best = new(DateTimeOffset.FromUnixTimeSeconds((long)t), value, total);
        }
        return best;
    }
    static Instance Map(uint id, JsonElement host, JsonElement part, JsonElement flow, JsonElement cpu, JsonElement memory, string? notice)
    {
        var c = Latest(cpu, false);
        var m = Latest(memory, true);
        var ip = Text(part, "ip");
        var cycle = Text(host, "billing_cycle");
        static int? Mb(double? bytes) => bytes / 1048576 is double mb && mb <= int.MaxValue
            ? (int)Math.Round(mb, MidpointRounding.AwayFromZero) : null;
        return new()
        {
            Id = Guid.Parse($"71716700-0000-4000-8000-{id:x12}"),
            ExternalId = id.ToString(CultureInfo.InvariantCulture),
            Remark = Text(host, "notes") ?? ip, MachineName = Text(host, "product_name"),
            MachineRegion = Text(Field(part, "data_center"), "iso"), MachineEntryHost = ip,
            OsName = Text(Field(part, "image"), "name"),
            Status = Text(host, "status")?.ToLowerInvariant() switch
            {
                "pending" => "creating", "suspended" => "stopped",
                "active" => Text(part, "power_status") switch
                {
                    "on" => "running", "off" or "suspend" => "stopped", "fault" => "error",
                    "pending" => "creating", _ => "unknown"
                },
                _ => "unknown"
            },
            ExpiresAt = Number(host, "due_time"),
            RenewalPrice = Number(host, "renew_amount") is double n
                ? "$" + n.ToString("0.00", CultureInfo.InvariantCulture) + (cycle == null ? "" : "/" + cycle) : null,
            CpuPct = c?.Value, CpuSample = c?.Time, MemorySample = m?.Time,
            RamMb = Mb(m?.Total), RamUsedMb = Mb(m?.Value),
            MonthlyTrafficGb = Number(flow, "total_num"), TrafficUsedGb = Number(flow, "used_num"),
            MonitorNotice = notice
        };
    }
}
