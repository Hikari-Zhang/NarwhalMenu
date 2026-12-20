namespace Narwhal;

// One deadline at a time. A closed panel may age the tray icon but never starts a fetch.
public sealed class RefreshClock
{
    public int Seconds { get; set; } = 30;
    public DateTimeOffset? Fetched { get; private set; }
    public DateTimeOffset? Failed { get; private set; }
    public DateTimeOffset RetryAt { get; private set; }
    public bool Blocked { get; private set; }
    public string? Error { get; private set; }
    public bool Force { get; set; }
    public bool Stale(DateTimeOffset now) => now >= Fetched?.AddMinutes(10);
    public bool Dim(DateTimeOffset now) => Error != null || Stale(now);
    public DateTimeOffset? Next(bool visible, bool busy)
    {
        if (!visible || busy || Blocked) return null;
        var due = Failed ?? (Force ? null : Fetched);
        var at = due?.AddSeconds(Seconds) ?? DateTimeOffset.MinValue;
        return at < RetryAt ? RetryAt : at;
    }
    public RefreshClock WithoutSnapshot() => new() { Seconds = Seconds, RetryAt = RetryAt };
    public void Reopen() => Failed = null;
    public void Success(DateTimeOffset fetched)
    {
        Fetched = fetched;
        Error = null;
        Failed = null;
        Blocked = Force = false;
    }
    public void Limit(CloudError e, DateTimeOffset now)
    {
        if (e.RetrySeconds > 0) RetryAt = now.AddSeconds(e.RetrySeconds);
    }
    public void Fail(CloudError e, DateTimeOffset now)
    {
        Limit(e, now);
        Error = e.Message;
        Failed = now;
        Blocked = e.Blocked;
    }
}
