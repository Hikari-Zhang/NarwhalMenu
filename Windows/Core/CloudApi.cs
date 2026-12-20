using System.Net;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Narwhal;

public sealed class CloudError(string message, bool blocked = false, int wait = 0, bool rejected = false) : Exception(message)
{
    public bool Blocked => blocked;
    public int RetrySeconds => wait;
    public bool Rejected => rejected || blocked || wait > 0;
    public static CloudError Incomplete() => new("列表不完整，请稍后刷新。");
    public static CloudError Invalid() => new("数据格式与预期不符，未更新。");
}

// Existing clients and tests can continue to inject the original HTTP adapter.
public sealed class CloudApi(HttpMessageHandler? handler = null) : NarwhalPlugin(handler);

public class NarwhalPlugin : IProviderPlugin
{
    public const string PluginId = "cloud.fuckip.narwhal";
    static readonly PluginManifest BuiltIn = PluginManifest.Read("narwhal.manifest.json");
    public PluginManifest Manifest => BuiltIn.Id == PluginId && BuiltIn.Origins["api"] == "https://api.fuckip.me"
        && BuiltIn.Origins["website"] == "https://dash.fuckip.me" ? BuiltIn : throw new InvalidDataException("独角鲸云清单无效。");
    public IReadOnlySet<string> Implemented { get; } = new HashSet<string>
    {
        "instances.read", "metrics.read", "traffic.read", "balance.read", "catalog.read",
        "instance.renew", "instance.restart", "console.connect", "console.send"
    };
    public ConsoleChannel CreateChannel() => new();
    public string NormalizeKey(string input) => Normalize(input);

    const string Origin = "https://api.fuckip.me/api/v1/";
    static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        NumberHandling = JsonNumberHandling.AllowReadingFromString,
        RespectNullableAnnotations = true
    };
    readonly HttpClient client;
    public NarwhalPlugin(HttpMessageHandler? handler = null)
    {
        client = new(handler ?? new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            AutomaticDecompression = DecompressionMethods.All
        })
        { Timeout = Timeout.InfiniteTimeSpan };
    }
    public void Dispose() => client.Dispose();

    public static string Normalize(string input)
    {
        static string Trim(string value) => value.Trim().Trim('\uFEFF', '\u200B').Trim();
        var key = Regex.Replace(Trim(input), @"^(?:authorization:[ \t]*)?bearer[ \t]+", "", RegexOptions.IgnoreCase);
        if (key.Length >= 2 && key[0] is '"' or '\'' && key[^1] == key[0]) key = Trim(key[1..^1]);
        if (key.Length == 0 || key.Contains("***") || key.Contains("...") || key.Any(c => c is < '!' or > '~'))
            throw new CloudError("请复制完整的 API Key，去除空格、隐藏符号或掩码。", true);
        return key;
    }

    async Task<T> Get<T>(string route, string? key, CancellationToken token, bool post = false)
    {
        using var req = new HttpRequestMessage(post ? HttpMethod.Post : HttpMethod.Get, Origin + route);
        req.Headers.Accept.ParseAdd("application/json");
        if (key != null) req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + Normalize(key));
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(key == null ? 180 : 25));
        try
        {
            using var response = await client.SendAsync(req, timeout.Token).ConfigureAwait(false);
            var status = (int)response.StatusCode;
            if (status == 429)
            {
                var retry = response.Headers.RetryAfter;
                double seconds = (retry?.Delta ?? (retry?.Date - DateTimeOffset.UtcNow))?.TotalSeconds ?? 60;
                var wait = (int)Math.Clamp(Math.Ceiling(seconds), 60, int.MaxValue);
                throw new CloudError($"平台限流，请至少等待 {wait} 秒。", wait: wait);
            }
            if (status == 403) throw new CloudError("访问被拒绝，请检查账号权限。", true);
            if (status is not (200 or 401))
                throw new CloudError($"服务器返回 HTTP {status}。", rejected: status is 400 or 404 or 405 or 422);
            var bytes = await response.Content.ReadAsByteArrayAsync(timeout.Token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            JsonDocument parsed;
            try { parsed = JsonDocument.Parse(bytes); }
            catch (JsonException) when (status == 401) { throw new CloudError("验证未通过，请核对 API Key。", true); }
            using var document = parsed;
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) throw CloudError.Invalid();
            var code = root.TryGetProperty("code", out var prop) && prop.ValueKind == JsonValueKind.Number
                && prop.TryGetInt32(out var value) ? value : (int?)null;
            if (status == 401 || code == 10002)
            {
                var message = root.TryGetProperty("msg", out var msg) ? msg.ToString().Trim().ToLowerInvariant() : "";
                throw new CloudError(message switch
                {
                    "authorization required" or "missing authorization header" => "平台未收到认证信息，请检查网络代理。",
                    "invalid api key" or "api key invalid" or "api key expired" or "api key revoked" => "API Key 已失效或被拒绝，请到官网核对。",
                    _ => "验证未通过，请核对 API Key。"
                }, true);
            }
            if (code == null) throw CloudError.Invalid();
            if (code != 0) throw new CloudError($"平台未能完成请求，错误码 {code}。", rejected: true);
            if (post) return default!;
            if (!root.TryGetProperty("data", out var data)) throw CloudError.Invalid();
            return data.Deserialize<T>(Json) ?? throw CloudError.Invalid();
        }
        catch (JsonException) { throw CloudError.Invalid(); }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { throw new CloudError("请求超时，请检查网络。"); }
        catch (HttpRequestException) { throw new CloudError("无法连接独角鲸云，请检查网络。"); }
    }

    record Profile(decimal? AvailableBalance);
    record Page([property: JsonRequired, JsonPropertyName("page")] int PageNumber, [property: JsonRequired] int Total, Instance[] Vms);
    record Catalog([property: JsonRequired] int Total, Plan[] Plans);

    public async Task<Snapshot> Snapshot(string key, CancellationToken token, bool includeBalance = true)
    {
        var rows = new List<Instance>();
        var ids = new HashSet<Guid>();
        int? total = null;
        for (int i = 1; ; i++)
        {
            var page = await Get<Page>($"vms?page={i}&page_size=20", key, token).ConfigureAwait(false);
            total ??= page.Total;
            if (page.PageNumber != i || page.Total != total || page.Vms == null) throw CloudError.Incomplete();
            foreach (var vm in page.Vms)
            {
                if (vm == null || vm.Id == Guid.Empty || !ids.Add(vm.Id)) throw CloudError.Incomplete();
                rows.Add(vm);
            }
            if (rows.Count == total) break;
            if (rows.Count > total || page.Vms.Length == 0) throw CloudError.Incomplete();
        }
        token.ThrowIfCancellationRequested();
        if (!includeBalance) return new(rows, null, DateTimeOffset.UtcNow);
        decimal? balance;
        try { balance = await Balance(key, token).ConfigureAwait(false); }
        catch (CloudError e) when (!e.Blocked && e.RetrySeconds == 0) { balance = null; }
        token.ThrowIfCancellationRequested();
        return new(rows, balance, DateTimeOffset.UtcNow);
    }

    public async Task<decimal?> Balance(string key, CancellationToken token) =>
        (await Get<Profile>("user/me", key, token).ConfigureAwait(false)).AvailableBalance;

    public async Task<Instance> Detail(Guid id, string key, CancellationToken token)
    {
        var vm = await Get<Instance>($"vms/{id}", key, token).ConfigureAwait(false);
        return vm.Id == id ? vm : throw CloudError.Incomplete();
    }

    Task IProviderPlugin.Submit(Guid id, Operation kind, string key) =>
        Get<object>($"vms/{id}/" + (kind == Operation.Renew ? "renew" : "restart"), key, CancellationToken.None, true);

    public async Task<Plan[]> Plans(CancellationToken token)
    {
        var catalog = await Get<Catalog>("plans?sort=price_asc", null, token).ConfigureAwait(false);
        if (catalog.Plans == null || catalog.Plans.Length != catalog.Total ||
            catalog.Plans.Any(p => p == null || p.Id == Guid.Empty || p.Name == null) ||
            catalog.Plans.Select(p => p.Id).Distinct().Count() != catalog.Total) throw CloudError.Incomplete();
        return catalog.Plans;
    }
}
