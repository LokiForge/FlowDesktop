using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Text.Unicode;

namespace Flow;

internal sealed record LogRow(string Id, string Time, string Level, string Source, string Message, string Detail, string Target);
internal sealed record Connection(Guid Id, string Host, string Ip, string Via, string Rule, string Process, int? Pid);
internal sealed record DirectFailure(Guid Id, DateTimeOffset Timestamp, string Host, int Port, string Reason,
    string Rule, string Network, string Process, int? Pid);

internal sealed record Sample(long Up, long Down, DateTimeOffset Timestamp,
    List<Connection> Connections, List<DirectFailure> Failures)
{
    static string Field(JsonElement item, string name) =>
        item.ValueKind == JsonValueKind.Object && item.TryGetProperty(name, out var data) &&
        data.ValueKind is JsonValueKind.Number or JsonValueKind.String ? data.ToString() : "";

    internal static Sample Read(JsonElement stats, FailureBuffer pending, TcpOwners owners, DateTimeOffset requested,
        HashSet<Guid> observed)
    {
        List<Connection> connections = [];
        HashSet<Guid> live = [];
        if (stats.TryGetProperty("connections", out var list) && list.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in list.EnumerateArray())
            {
                string id = Field(item, "id");
                if (id.Length is 0 or > 128 || !item.TryGetProperty("metadata", out var meta) ||
                    !item.TryGetProperty("chains", out var chain) || chain.ValueKind != JsonValueKind.Array ||
                    chain.GetArrayLength() == 0 || chain[0].ValueKind != JsonValueKind.String) continue;
                if (!Guid.TryParse(id, out var key)) key = new Guid(SHA256.HashData(Encoding.UTF8.GetBytes(id)).AsSpan(0, 16));
                // Keep every active ID even when the core enumerates connections in a new order.
                if (!live.Add(key) || observed.Contains(key) || connections.Count >= 500) continue;
                string host = Field(meta, "host").TrimEnd('.').ToLowerInvariant();
                if (host.Length > 253 || host.Any(c => !char.IsLetterOrDigit(c) && c is not ('.' or '-' or '_'))) host = "";
                string ip = IPAddress.TryParse(Field(meta, "destinationIP"), out var address) ? address.ToString() : "";
                if (host == "" && ip == "") continue;
                string process = Journal.ProcessName(Field(meta, "process"));
                if (process == "") process = Journal.ProcessName(Field(meta, "processPath"));
                int? pid = null;
                if (Field(meta, "network") == "tcp" && ushort.TryParse(Field(meta, "sourcePort"), out var localPort)
                    && ushort.TryParse(Field(meta, "destinationPort"), out var port))
                    pid = owners.Find(Field(meta, "sourceIP"), localPort, host == "" ? ip : host, port, requested);
                string rule = Journal.Clean($"{Field(item, "rule")} {Field(item, "rulePayload")}".Trim(), 300);
                connections.Add(new(key, host, ip, Journal.Clean(chain[0].GetString()!, 256), rule, process, pid));
            }
        }
        observed.Clear();
        observed.UnionWith(live);
        return new(stats.GetProperty("uploadTotal").GetInt64(), stats.GetProperty("downloadTotal").GetInt64(),
            requested, connections, pending.Take(owners));
    }
}

// All mutations are serialized by the UI. Only normalized records reach disk.
internal sealed class Journal
{
    sealed record Event(Guid Id, DateTimeOffset Timestamp, string Level, string Message, Connection? Connection = null);
    static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
        Encoder = JavaScriptEncoder.Create(UnicodeRanges.All)
    };

    sealed class History<T> where T : class
    {
        readonly string path;
        readonly Func<T, DateTimeOffset> timestamp;
        public List<T> Items { get; private set; } = [];

        public History(string folder, string name, Func<T, DateTimeOffset> timestamp)
        {
            path = Path.Combine(folder, name + ".jsonl");
            this.timestamp = timestamp;
            try
            {
                CheckDirectory();
                if (!File.Exists(path)) { Save(); return; }
                var file = new FileInfo(path);
                if (file.Attributes.HasFlag(FileAttributes.ReparsePoint) || file.Length > 16 * 1024 * 1024) return;
                foreach (string line in File.ReadLines(path).TakeLast(500))
                {
                    try
                    {
                        if (JsonSerializer.Deserialize<T>(line, Json) is { } entry) Items.Add(entry);
                    }
                    catch (JsonException) { } // Skip a corrupt entry without losing the rest.
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }

        public void Append(List<T> batch)
        {
            if (batch.Count == 0) return;
            Items = Items.Concat(batch).OrderBy(timestamp).TakeLast(500).ToList();
            try { Save(); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // Still available in memory.
        }

        public void Clear()
        {
            Items.Clear();
            Save();
        }

        void CheckDirectory()
        {
            if (Directory.CreateDirectory(Path.GetDirectoryName(path)!).Attributes.HasFlag(FileAttributes.ReparsePoint))
                throw new IOException("日志目录不能是链接。");
        }

        void Save()
        {
            CheckDirectory();
            string temp = $"{path}.{Guid.NewGuid():N}.tmp";
            try
            {
                using (var file = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                using (var writer = new StreamWriter(file))
                    foreach (var item in Items) writer.WriteLine(JsonSerializer.Serialize(item, Json));
                File.Move(temp, path, true);
            }
            finally { File.Delete(temp); }
        }
    }

    readonly History<Event> info;
    readonly History<Event> errors;
    readonly History<DirectFailure> direct;
    HashSet<Guid> active;
    DateTimeOffset cutoff;
    public long Version { get; private set; }

    public Journal(string folder)
    {
        info = new(folder, "info", e => e.Timestamp);
        errors = new(folder, "error", e => e.Timestamp);
        direct = new(folder, "direct-failures", e => e.Timestamp);
        active = info.Items.Where(e => e.Connection != null).Select(e => e.Id).ToHashSet();
    }

    // Treat subscription links, node labels and event text as untrusted input.
    static readonly Regex Sensitive = new(
        @"(?i)(?:[a-z][a-z0-9+.-]{0,31}(?::|%3a))?(?:\\?/|%2f){2}\S*|(?:[a-z]:\\|\\\\)[^\r\n]*|(?:token|password|secret|authorization)\s*[:=]\s*(?:bearer\s+)?\S+",
        RegexOptions.CultureInvariant);

    internal static string Clean(string value, int limit)
    {
        string safe = Sensitive.Replace(value[..Math.Min(value.Length, 4096)], "[redacted]");
        return new string(safe.Take(limit).Select(c => char.IsControl(c) ? ' ' : c).ToArray());
    }

    internal static string ProcessName(string raw)
    {
        if (raw.Length > 4096 || raw.Contains("://") || raw.Contains(@":\/\/") ||
            raw.IndexOfAny(['@', '?', '#', '%']) >= 0 || raw.Any(char.IsControl))
            return "";
        string name = raw[(raw.LastIndexOfAny(['/', '\\']) + 1)..].Trim();
        return name.Length is 0 or > 255 || name.Contains(':') || name.ToLowerInvariant() is "." or ".." or "-" or "unknown"
            ? "" : name;
    }

    public void Record(string message, bool error = false)
    {
        (error ? errors : info).Append([new(Guid.NewGuid(), DateTimeOffset.UtcNow,
            error ? "error" : "info", Clean(message, 512))]);
        Version++;
    }

    public void Ingest(Sample sample)
    {
        HashSet<Guid> current = [];
        List<Event> fresh = [];
        foreach (var entry in sample.Connections)
        {
            if (!current.Add(entry.Id) || active.Contains(entry.Id) || sample.Timestamp <= cutoff) continue;
            string message = Join(entry.Process, entry.Host, entry.Ip, entry.Via, entry.Rule);
            fresh.Add(new(entry.Id, sample.Timestamp, "info", "连接 " + message, entry));
        }
        active = current;
        info.Append(fresh);
        var seen = direct.Items.Select(f => f.Id).ToHashSet();
        var failed = sample.Failures.Where(f => f.Timestamp > cutoff && seen.Add(f.Id)).ToList();
        direct.Append(failed);
        errors.Append(failed.Select(f => new Event(f.Id, f.Timestamp, "error",
            "直连失败 " + Join(Endpoint(f), f.Process, Pid(f.Pid), f.Reason, f.Rule))).ToList());
        if (fresh.Count + failed.Count > 0) Version++;
    }

    public void Clear()
    {
        cutoff = DateTimeOffset.UtcNow;
        Version++;
        // Keep the active connection IDs so a pending poll cannot repopulate the list.
        bool failed = false;
        foreach (var clear in new Action[] { info.Clear, errors.Clear, direct.Clear })
            try { clear(); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { failed = true; }
        if (failed) throw new IOException("部分日志文件无法清空，请检查目录权限。");
    }

    static string Join(params string[] items) => string.Join(" · ", items.Where(s => !string.IsNullOrEmpty(s)));
    static string Pid(int? value) => value is > 0 ? $"PID {value}" : "";
    static string Endpoint(DirectFailure f) => f.Host.Contains(':') ? $"[{f.Host}]:{f.Port}" : $"{f.Host}:{f.Port}";
    static string Clock(DateTimeOffset value) => value.ToLocalTime().ToString("HH:mm:ss", CultureInfo.InvariantCulture);

    static LogRow Row(Event e)
    {
        if (e.Connection is not { } c)
            return new(e.Id.ToString(), Clock(e.Timestamp), e.Level, "", e.Message, "", "");
        string target = c.Host == "" ? c.Ip : c.Host;
        string via = c.Via == "DIRECT" ? "直连" : Join("代理", c.Via);
        return new(e.Id.ToString(), Clock(e.Timestamp), "info", c.Process == "" ? "来源未知" : c.Process,
            target, Join(c.Host == "" ? "" : c.Ip, via, c.Rule, Pid(c.Pid)), target);
    }

    static LogRow Row(DirectFailure f) => new(f.Id.ToString(), Clock(f.Timestamp), "error",
        f.Process == "" ? "来源未知" : f.Process, Endpoint(f), Join("直连失败", f.Network, f.Rule, f.Reason, Pid(f.Pid)), f.Host);

    public IEnumerable<LogRow> Rows
    {
        get
        {
            var failures = direct.Items.Select(f => f.Id).ToHashSet();
            return info.Items.Concat(errors.Items.Where(e => !failures.Contains(e.Id)))
                .Select(e => (e.Timestamp, Item: Row(e)))
                .Concat(direct.Items.Select(f => (f.Timestamp, Item: Row(f))))
                .OrderBy(e => e.Timestamp).Reverse().Select(e => e.Item);
        }
    }
}
