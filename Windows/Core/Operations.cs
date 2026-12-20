using System.Text.Json;
using System.Text.Json.Serialization;

namespace Narwhal;

public enum Operation { Renew, Restart }

public record Review(Instance Vm, Operation Kind, decimal? Balance)
{
    public string Label => Kind == Operation.Renew ? "续费" : "重启";
    public string? Problem()
    {
        if (Kind == Operation.Restart) return Vm.Running ? null : "仅运行中的实例可重启。";
        if (Vm.Power is not ("运行中" or "已停止")) return "当前状态无法续费，请前往官网核对。";
        if (Vm.Expiry == null || Vm.PriceMonthly is null or < 0 || Balance == null)
            return "未能核实到期时间、月价或可用余额。";
        if (Vm.HostExpiry <= DateTimeOffset.UtcNow || Vm.HostExpiry <= Vm.Expiry) return "已达到宿主机续期上限。";
        return Balance < Vm.PriceMonthly ? "可用余额不足，请前往官网充值。" : null;
    }

    public bool Matches(Instance next) => Vm.SameTarget(next) && (Kind == Operation.Restart ||
        (Vm.Expiry == next.Expiry && Vm.HostExpiry == next.HostExpiry && Vm.PriceMonthly == next.PriceMonthly
        && Vm.AutoRenew == next.AutoRenew));
}

public sealed record Pending(Guid Id, [property: JsonRequired] Guid? Owner, [property: JsonRequired] Operation Kind, DateTimeOffset? Previous,
    DateTimeOffset Created, bool Accepted = false, bool SawRestart = false)
{
    [JsonIgnore] public string Label => Kind == Operation.Renew ? "续费" : "重启";
    [JsonIgnore]
    public string Note => !Accepted ? $"{Label}结果未确认，请到官网核对，切勿重复提交。" :
        Kind == Operation.Renew ? "平台已受理续费，等待到期时间更新。" :
        SawRestart ? "重启中，等待恢复运行。" : "平台已受理重启，尚未观察到完整重启过程。";
    public bool For(Instance vm) => vm.Id == Id && vm.UserId == Owner;
}

public static class LocalFiles
{
    public static T Read<T>(string file, T initial)
    {
        try { return JsonSerializer.Deserialize<T>(File.ReadAllBytes(file)) ?? throw new JsonException(); }
        catch (FileNotFoundException) { return initial; }
        catch (DirectoryNotFoundException) { return initial; }
    }

    public static void Save<T>(string file, T value)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        var temp = file + "." + Guid.NewGuid() + ".tmp";
        try
        {
            using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, value);
                stream.Flush(true);
            }
            File.Move(temp, file, true);
        }
        finally { File.Delete(temp); }
    }
}

public sealed class Operations(IProviderPlugin api, string file)
{
    List<Pending> journal = [];
    public bool StorageFailed { get; private set; }
    public bool Sending { get; private set; }
    public Pending? Find(Instance vm) => journal.Find(p => p.For(vm));
    public const string StorageError = "待核对记录读写失败，已暂停操作。请检查本机存储后刷新。";

    void Update(Action<List<Pending>> change)
    {
        try
        {
            var rows = LocalFiles.Read<List<Pending>>(file, []);
            if (rows.Any(p => p == null || p.Id == Guid.Empty || p.Created == default || !Enum.IsDefined(p.Kind))
                || rows.DistinctBy(p => (p.Id, p.Owner)).Count() != rows.Count) throw new JsonException();
            var before = rows.ToArray();
            change(rows);
            if (!before.SequenceEqual(rows)) LocalFiles.Save(file, rows);
            journal = rows;
            StorageFailed = false;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            StorageFailed = true;
            throw new CloudError(StorageError);
        }
    }

    public string? Reconcile(IEnumerable<Instance> instances)
    {
        string? notice = null;
        Update(rows =>
        {
            foreach (var vm in instances)
            {
                var index = rows.FindIndex(p => p.For(vm));
                if (index < 0) continue;
                var entry = rows[index];
                if (entry.Kind == Operation.Renew && vm.Expiry > entry.Previous)
                    notice = $"{vm.Name} · 已核实到期时间延至 {vm.Expiry?.LocalDateTime:g}";
                else if (entry.Kind == Operation.Restart && entry.SawRestart && vm.Running)
                    notice = $"{vm.Name} · 已观察到重启，实例已恢复运行。";
                else
                {
                    if (entry.Kind == Operation.Restart && vm.Power == "重启中")
                        rows[index] = entry with { SawRestart = true };
                    continue;
                }
                rows.RemoveAt(index);
            }
        });
        return notice;
    }

    public void Acknowledge(Pending entry) => Update(rows => rows.Remove(entry));

    public async Task<Review> Inspect(Instance vm, Operation kind, string key, CancellationToken ct)
    {
        var latest = await api.Detail(vm.Id, key, ct);
        var balance = kind == Operation.Renew ? await api.Balance(key, ct) : null;
        ct.ThrowIfCancellationRequested();
        if (!new Review(vm, kind, null).Matches(latest)) throw new CloudError("实例信息已变化，请刷新后重新确认。");
        return new(latest, kind, balance);
    }

    // Called on the UI thread. A cancelled review cannot cross the durable commit point.
    public async Task<string> Confirm(Review review, string key, CancellationToken ct, Action committed)
    {
        var latest = await Inspect(review.Vm, review.Kind, key, ct);
        ct.ThrowIfCancellationRequested();
        if (latest.Balance != review.Balance) throw new CloudError("余额已变化，请刷新后重新确认。");
        if (latest.Problem() is string problem) throw new CloudError(problem);
        var vm = latest.Vm;
        var entry = new Pending(vm.Id, vm.UserId, review.Kind, vm.Expiry, DateTimeOffset.UtcNow);
        Update(rows =>
        {
            if (rows.Any(p => p.For(vm))) throw new CloudError("该实例有待核对操作，请先核对。");
            rows.Add(entry);
        });
        Sending = true;
        try
        {
            committed();
            try { await api.Submit(vm.Id, review.Kind, key); }
            catch (CloudError e) when (e.Rejected)
            {
                Update(rows => rows.Remove(entry));
                throw;
            }
            catch (Exception) { return entry.Note; }
            var accepted = entry with { Accepted = true };
            Update(rows => { if (rows.Remove(entry)) rows.Add(accepted); });
            return accepted.Note;
        }
        finally { Sending = false; }
    }
}
