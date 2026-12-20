using System.Globalization;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;

namespace Narwhal;

public record Shortcut(Guid Id, string Name, string Line)
{
    public static Shortcut[] Defaults(Instance vm)
    {
        var alpine = $"{vm.OsName} {vm.OsImage}".Contains("alpine", StringComparison.OrdinalIgnoreCase);
        return [
            new(Guid.NewGuid(), "重启 Xray", alpine ? "rc-service xray restart" : "systemctl restart xray.service"),
            new(Guid.NewGuid(), "Xray 状态", alpine ? "rc-service xray status" : "systemctl --no-pager status xray.service"),
            new(Guid.NewGuid(), "运行时间", "uptime"), new(Guid.NewGuid(), "磁盘用量", "df -h"),
            new(Guid.NewGuid(), "内存用量", "free -m")
        ];
    }

    public static bool Valid(string? text) => !string.IsNullOrWhiteSpace(text) && Encoding.UTF8.GetByteCount(text) <= 4096 &&
        !text.EnumerateRunes().Any(r => Rune.GetUnicodeCategory(r) is UnicodeCategory.Control
            or UnicodeCategory.Format or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator);
    public bool Allowed(IEnumerable<Shortcut> items) => Valid(Name) && Name.Length <= 32 && Valid(Line)
        && !items.Any(i => i.Id != Id && string.Equals(i.Name, Name, StringComparison.OrdinalIgnoreCase));
}

public sealed class CommandStore(string folder, Instance vm, bool demo)
{
    readonly string file = Path.Combine(folder, "commands", $"{(demo ? "demo" : vm.UserId?.ToString() ?? "live")}-{vm.Id}.json");
    public List<Shortcut> Read()
    {
        var items = LocalFiles.Read<List<Shortcut>>(file, [.. Shortcut.Defaults(vm)]);
        if (items.Any(i => i == null) || items.DistinctBy(i => i.Id).Count() != items.Count ||
            items.Any(i => !i.Allowed(items))) throw new JsonException();
        return items;
    }
    public void Save(List<Shortcut> items) => LocalFiles.Save(file, items);
}

public sealed class ConsoleChannel : IDisposable
{
    readonly ClientWebSocket socket = new();
    readonly HttpMessageInvoker transport = new(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false });
    public static Uri Endpoint(Guid id, string key) =>
        new($"wss://api.fuckip.me/api/v1/vms/{id}/console?token={Uri.EscapeDataString(NarwhalPlugin.Normalize(key))}&cols=80&rows=24");

    public async Task Connect(Guid id, string key, CancellationToken ct)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(15));
        await socket.ConnectAsync(Endpoint(id, key), transport, timeout.Token);
    }
    public async Task Read(Transcript transcript, CancellationToken ct)
    {
        var buffer = new byte[8192];
        int size = 0;
        while (true)
        {
            var result = await socket.ReceiveAsync(buffer.AsMemory(), ct).ConfigureAwait(false);
            if (result.MessageType == WebSocketMessageType.Close) return;
            size += result.Count;
            if (size > 256 * 1024) throw new IOException();
            if (result.EndOfMessage) size = 0;
            transcript.Append(buffer.AsSpan(0, result.Count));
        }
    }
    public static byte[] Frame(string line) => Shortcut.Valid(line) ? Encoding.UTF8.GetBytes(line + "\r")
        : throw new ArgumentException("仅支持 4096 字节以内的单行命令。");
    public Task Write(string line, CancellationToken ct) =>
        socket.SendAsync(new ArraySegment<byte>(Frame(line)), WebSocketMessageType.Binary, true, ct);
    public void Dispose()
    {
        socket.Dispose();
        transport.Dispose();
    }
}

// Retain partial UTF-8 sequences and escape state between WebSocket fragments.
public sealed class Transcript
{
    const int Limit = 24 * 1024;
    enum Escape { Text, Start, Csi, String, End }
    Escape escape;
    bool cr, truncated, dirty;
    readonly List<byte> bytes = [];
    public void Append(ReadOnlySpan<byte> part)
    {
        lock (bytes)
        {
            foreach (var b in part)
            {
                switch (escape)
                {
                    case Escape.Start:
                        escape = b switch { 91 => Escape.Csi, 93 or 80 or 94 or 95 => Escape.String, _ => Escape.Text };
                        continue;
                    case Escape.Csi: if (b is >= 64 and <= 126) escape = Escape.Text; continue;
                    case Escape.String: if (b == 7) escape = Escape.Text; if (b == 27) escape = Escape.End; continue;
                    case Escape.End: escape = b == 92 ? Escape.Text : Escape.String; continue;
                }
                if (b == 27) { escape = Escape.Start; continue; }
                if (b == 13) { cr = true; continue; }
                if (cr && b != 10)
                    while (bytes.Count > 0 && bytes[^1] != 10) bytes.RemoveAt(bytes.Count - 1);
                cr = false;
                if (b == 8)
                {
                    while (bytes.Count > 0 && (bytes[^1] & 192) == 128) bytes.RemoveAt(bytes.Count - 1);
                    if (bytes.Count > 0 && bytes[^1] != 10) bytes.RemoveAt(bytes.Count - 1);
                }
                else if (b is 9 or 10 or >= 32 and not 127) bytes.Add(b);
            }
            if (bytes.Count > Limit)
            {
                int start = bytes.Count - Limit;
                while (start < bytes.Count && (bytes[start] & 192) == 128) start++;
                bytes.RemoveRange(0, start);
                truncated = true;
            }
            dirty = true;
        }
    }
    public void Clear()
    {
        lock (bytes) { bytes.Clear(); cr = truncated = false; escape = Escape.Text; dirty = true; }
    }
    public string? Take()
    {
        lock (bytes)
        {
            if (!dirty) return null;
            dirty = false;
            return (truncated ? "… 仅显示最近 24 KiB …\n" : "") + Encoding.UTF8.GetString(bytes.ToArray());
        }
    }
}
