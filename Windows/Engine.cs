using System.Buffers.Binary;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Flow;

// One serialized owner per core. Offline instances never create an adapter.
internal sealed class Engine : IDisposable
{
    readonly string root;
    readonly string executable;
    readonly string rules;
    readonly string secret = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
    readonly string controller;
    readonly HttpClient client;
    readonly Process child = new();
    readonly FailureBuffer failures = new();
    readonly TcpOwners owners = new();
    readonly HashSet<Guid> observed = [];
    IDisposable? job;
    bool started;
    bool disposed;
    bool tunnel;
    string? activeConfig;
    public int? ClosedConnections { get; private set; }
    public string? ConnectionWarning { get; private set; }
    public bool Alive => started && !disposed && !child.HasExited;

    public Engine(string rootFolder, string binary, string rulesFolder)
    {
        root = Path.Combine(rootFolder, $"run-{Guid.NewGuid():N}");
        executable = binary;
        rules = Path.GetFullPath(rulesFolder);
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        controller = listener.LocalEndpoint.ToString()!;
        client = new HttpClient(new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false, UseCookies = false })
        {
            BaseAddress = new Uri("http://" + controller), Timeout = TimeSpan.FromSeconds(30)
        };
        client.DefaultRequestHeaders.Authorization = new("Bearer", secret);
    }

    public static void RemoveStaleRuns(string parent)
    {
        foreach (var path in Directory.EnumerateDirectories(parent, "run-*"))
            if (Guid.TryParseExact(Path.GetFileName(path)[4..], "N", out _) &&
                !File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint)) Remove(path);
    }

    static void Remove(string path)
    {
        try { Directory.Delete(path, true); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    async Task<(string File, Guid Generation)> StageAsync(Library library, bool tun, bool initial)
    {
        if (library.Page.Mode == "绕过大陆")
        {
            var directory = new DirectoryInfo(rules);
            if (!directory.Exists || directory.Attributes.HasFlag(FileAttributes.ReparsePoint))
                throw new InvalidDataException("无法读取分流规则目录，请检查 Flow 安装文件。");
            foreach (string name in Profile.LocalRules)
            {
                var file = new FileInfo(Profile.RulePath(rules, name));
                if (!file.Exists || file.Attributes.HasFlag(FileAttributes.ReparsePoint) || file.Length == 0)
                    throw new InvalidDataException($"分流文件 {name}.mrs 缺失或不可用，请检查 Flow 安装文件。");
            }
        }
        var id = Guid.NewGuid();
        string folder = Path.Combine(root, id.ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var config = JsonNode.Parse(Profile.Build(library.Entries.Count, library.Page, tun, controller, secret, rules, id))!;
            // Prepare DNS/sniffing up front. Enable routing only after selecting the user's node.
            if (initial && tun) config["tun"]!["enable"] = false;
            if (tun) config["find-process-mode"] = "always";
            config["tun"]!["device"] = "Flow";
            var entries = library.Entries;
            if (entries.Any(e => e.Data.Length is 0 or > 8 * 1024 * 1024) ||
                entries.Sum(e => (long)e.Data.Length) > 20 * 1024 * 1024)
                throw new InvalidDataException("订阅文件为空或超出大小限制。");
            for (int i = 0; i < entries.Count; i++)
            {
                string feed = $"feed-{i}";
                await File.WriteAllBytesAsync(Path.Combine(folder, feed + ".txt"), entries[i].Data);
            }
            var path = Path.Combine(folder, "config.json");
            await File.WriteAllTextAsync(path, config.ToJsonString());
            return (path, id);
        }
        catch { Remove(folder); throw; }
    }

    public async Task<Library> StartAsync(Library library, bool tun)
    {
        if (started || disposed) throw new InvalidOperationException();
        try { return await StartCoreAsync(library, tun); }
        catch { await StopAsync(); throw; }
    }

    async Task<Library> StartCoreAsync(Library library, bool tun)
    {
        if (OperatingSystem.IsWindows())
        {
            using var stream = File.OpenRead(executable);
            string digest = Convert.ToHexString(await SHA256.HashDataAsync(stream));
            if (digest != "C9FD94DDD922BBF0151D046F3B3DB4F4BE02DA9F8BFC32CF288ACDE0CD507F27")
                throw new InvalidDataException("内核校验失败，请重新解压完整的 Flow 压缩包。");
        }
        var (file, generation) = await StageAsync(library, tun, true);
        var info = new ProcessStartInfo(executable)
        {
            WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
            ArgumentList = { "-d", root, "-f", file }
        };
        foreach (string key in info.Environment.Keys.Where(k => k.StartsWith("CLASH_", StringComparison.OrdinalIgnoreCase)).ToArray())
            info.Environment.Remove(key);
        info.Environment.Remove("SKIP_SAFE_PATH_CHECK");
        info.Environment["SAFE_PATHS"] = Profile.SafePaths(rules);
        child.StartInfo = info;
        started = child.Start();
        if (!started) throw new InvalidDataException("内核无法启动。");
        if (OperatingSystem.IsWindows()) job = Job.Attach(child);
        // Drain both streams without persisting raw core output or subscription data.
        _ = failures.DrainAsync(child.StandardOutput);
        _ = failures.DrainAsync(child.StandardError);
        for (int i = 0; ; i++)
        {
            if (!Alive || i >= 100) throw new InvalidDataException("内核启动失败，请检查订阅和规则文件。");
            try { await GetAsync("/version"); break; }
            catch (HttpRequestException) { await Task.Delay(80); }
        }
        Library result = await InspectAsync(library, generation);
        if (tun)
        {
            tunnel = true;
            await SetTunnelAsync(true);
            await CheckTunnelAsync();
        }
        activeConfig = file;
        return result;
    }

    async Task<JsonElement> GetAsync(string path, int seconds = 4)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
        return await client.GetFromJsonAsync<JsonElement>(path, deadline.Token);
    }

    async Task SendAsync(HttpMethod method, string path, object body, int seconds = 10)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
        using var request = new HttpRequestMessage(method, path) { Content = JsonContent.Create(body) };
        using var response = await client.SendAsync(request, deadline.Token);
        response.EnsureSuccessStatusCode();
    }

    Task SetTunnelAsync(bool enable) => SendAsync(HttpMethod.Patch, "/configs", new { tun = new { enable } }, enable ? 10 : 2);

    public static bool AdapterUp() => NetworkInterface.GetAllNetworkInterfaces().Any(n =>
        n.Name == "Flow" && n.OperationalStatus == OperationalStatus.Up &&
        n.GetIPProperties().UnicastAddresses.Any(a => a.Address.ToString() == "198.18.0.1"));

    async Task CheckTunnelAsync()
    {
        if ((await GetAsync("/configs")).GetProperty("tun").GetProperty("enable").GetBoolean())
            for (int i = 0; i < 60 && Alive; i++)
            {
                if (AdapterUp()) return;
                await Task.Delay(100);
            }
        throw new InvalidDataException("Flow 虚拟网卡未就绪，请检查管理员权限并关闭其他 TUN 或 VPN。");
    }

    internal static void VerifyRules(Page page, JsonElement table, JsonElement sets = default)
    {
        // /configs can return success with zero usable entries in a file provider.
        if (page.Mode == "绕过大陆")
        {
            foreach (string name in Profile.LocalRules)
                if (sets.ValueKind != JsonValueKind.Object || !sets.TryGetProperty("providers", out var providers) ||
                    providers.ValueKind != JsonValueKind.Object || !providers.TryGetProperty(name, out var provider) ||
                    provider.ValueKind != JsonValueKind.Object || !provider.TryGetProperty("ruleCount", out var count) ||
                    count.ValueKind != JsonValueKind.Number || !count.TryGetInt32(out int n) || n <= 0)
                    throw new InvalidDataException($"规则集 {name} 未加载，无法启用「绕过大陆」。请检查安装文件。");
        }
        var expected = Profile.Rules(page);
        if (table.ValueKind != JsonValueKind.Object || !table.TryGetProperty("rules", out var rows) ||
            rows.ValueKind != JsonValueKind.Array || rows.GetArrayLength() != expected.Length ||
            !rows.EnumerateArray().Zip(expected, MatchesRule).All(match => match))
            throw new InvalidDataException("内核分流规则与方案不一致，未应用本次更改。");
    }

    static bool MatchesRule(JsonElement row, string expression)
    {
        string[] parts = expression.Split(',');
        string? type = parts[0] switch
        {
            "MATCH" => "Match",
            "DOMAIN-SUFFIX" => "DomainSuffix",
            "IP-CIDR" or "IP-CIDR6" => "IPCIDR",
            "RULE-SET" => "RuleSet",
            _ => null
        };
        bool Is(string field, string value) => row.TryGetProperty(field, out var item) &&
            item.ValueKind == JsonValueKind.String && item.ValueEquals(value);
        return type != null && row.ValueKind == JsonValueKind.Object && Is("type", type) &&
            Is("payload", type == "Match" ? "" : parts[1]) && Is("proxy", parts[type == "Match" ? 1 : 2]) &&
            !(row.TryGetProperty("extra", out var extra) && extra.ValueKind == JsonValueKind.Object &&
                extra.TryGetProperty("disabled", out var disabled) && disabled.ValueKind == JsonValueKind.True);
    }

    async Task<Library> InspectAsync(Library library, Guid generation)
    {
        var sets = library.Page.Mode == "绕过大陆" ? await GetAsync("/providers/rules") : default;
        VerifyRules(library.Page, await GetAsync("/rules"), sets);
        var group = await GetAsync("/proxies/PROXY");
        var providers = (await GetAsync("/providers/proxies")).GetProperty("providers");
        List<Entry> entries = [];
        for (int i = 0; i < library.Entries.Count; i++)
        {
            if (!providers.TryGetProperty(Profile.FeedName(i, generation), out var provider) ||
                !provider.TryGetProperty("proxies", out var list) ||
                list.ValueKind != JsonValueKind.Array || list.GetArrayLength() == 0)
                throw new InvalidDataException($"第 {i + 1} 个订阅没有可用节点。");
            entries.Add(library.Entries[i] with { Count = list.GetArrayLength() });
        }
        var nodes = group.GetProperty("all").Deserialize<List<string>>()!;
        if (nodes.Count == 0 || nodes.Count != entries.Sum(e => e.Count) || nodes.Distinct().Count() != nodes.Count ||
            nodes.Any(n => string.IsNullOrWhiteSpace(n) || n.Any(char.IsControl) ||
                n is "DIRECT" or "REJECT" or "PASS" or "GLOBAL" or "PROXY"))
            throw new InvalidDataException("节点名称无效、重复或与内置策略冲突。");
        string current = group.GetProperty("now").GetString()!;
        string selected = nodes.Contains(library.Selection) ? library.Selection : nodes[0];
        if (current != selected) await SelectAsync(selected);
        return library with { Entries = entries, Nodes = nodes, Selection = selected };
    }

    public async Task SelectAsync(string name)
    {
        await SendAsync(HttpMethod.Put, "/proxies/PROXY", new { name });
        if ((await GetAsync("/proxies/PROXY")).GetProperty("now").GetString() != name)
            throw new InvalidDataException("内核未切换到指定节点。");
    }

    public async Task<Dictionary<string, int>> TestAsync(string url)
    {
        string path = "/group/PROXY/delay?url=" + Uri.EscapeDataString(url) + "&timeout=4500";
        return (await GetAsync(path, 28)).Deserialize<Dictionary<string, int>>()!;
    }

    public async Task<(long Up, long Down)> TotalsAsync()
    {
        var stats = await GetAsync("/connections");
        return (stats.GetProperty("uploadTotal").GetInt64(), stats.GetProperty("downloadTotal").GetInt64());
    }

    public async Task<Sample> CaptureAsync()
    {
        var requested = DateTimeOffset.UtcNow;
        var stats = await GetAsync("/connections");
        if (tunnel && OperatingSystem.IsWindows()) await Task.Run(owners.Sample);
        ObjectDisposedException.ThrowIf(disposed, this);
        return Sample.Read(stats, failures, owners, requested, observed);
    }

    public async Task<(long Up, long Down)> SampleAsync(Journal journal)
    {
        var sample = await CaptureAsync();
        journal.Ingest(sample);
        return (sample.Up, sample.Down);
    }

    // Each generation has its own files. Keep the old generation until the new one is accepted.
    public async Task<Library> ReloadAsync(Library next, Library previous)
    {
        ClosedConnections = null;
        ConnectionWarning = null;
        string old = activeConfig ?? throw new InvalidOperationException();
        var change = RoutingChange.Between(previous.Page, next.Page);
        var staged = await StageAsync(next, tunnel, false);
        async Task<Library> Apply((string File, Guid Generation) config, Library desired)
        {
            await SendAsync(HttpMethod.Put, "/configs?force=true", new { path = config.File });
            var result = await InspectAsync(desired, config.Generation);
            if (tunnel)
            {
                if (!(await GetAsync("/configs")).GetProperty("tun").GetProperty("enable").GetBoolean())
                    await SetTunnelAsync(true);
                await CheckTunnelAsync();
            }
            return result;
        }
        var reloadStarted = DateTimeOffset.UtcNow;
        Library state;
        try
        {
            state = await Apply(staged, next);
            activeConfig = staged.File;
            Remove(Path.GetDirectoryName(old)!);
        }
        catch
        {
            try
            {
                // Recreate the last accepted generation even if its staged files were removed.
                var restored = await StageAsync(previous, tunnel, false);
                await Apply(restored, previous);
                activeConfig = restored.File;
                Remove(Path.GetDirectoryName(old)!);
            }
            catch
            {
                await StopAsync();
                throw new InvalidDataException("无法恢复上次的分流方案，内核已停止，请检查安装文件后重新连接。");
            }
            Remove(Path.GetDirectoryName(staged.File)!);
            throw;
        }
        // Connection cleanup must only run after the new policy is verified.
        // A cleanup timeout must not roll back an otherwise valid policy.
        if (change != null) await CloseStaleConnectionsAsync(change, reloadStarted);
        return state;
    }

    async Task CloseStaleConnectionsAsync(RoutingChange change, DateTimeOffset reloadStarted)
    {
        const string partial = "部分旧连接未关闭，请重新打开受影响的页面";
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        try
        {
            // Read the complete table, including idle browser sockets that may
            // be absent from the capped UI sample. Mihomo returns null when idle.
            var table = await client.GetFromJsonAsync<JsonElement>("/connections", deadline.Token);
            if (table.ValueKind != JsonValueKind.Object || !table.TryGetProperty("connections", out var rows) ||
                rows.ValueKind is not (JsonValueKind.Array or JsonValueKind.Null))
                throw new JsonException();
            ClosedConnections = 0;
            if (rows.ValueKind == JsonValueKind.Null) return;
            foreach (var row in rows.EnumerateArray())
            {
                deadline.Token.ThrowIfCancellationRequested();
                if (!change.NeedsReconnect(row, reloadStarted)) continue;
                // Never send a DELETE to the collection or to an arbitrary path.
                if (!row.TryGetProperty("id", out var field) || field.ValueKind != JsonValueKind.String ||
                    !field.TryGetGuid(out var id))
                {
                    ConnectionWarning = partial;
                    continue;
                }
                using var response = await client.DeleteAsync($"/connections/{id:D}", deadline.Token);
                if (response.IsSuccessStatusCode) ClosedConnections++;
                else if (response.StatusCode != HttpStatusCode.NotFound) ConnectionWarning = partial;
            }
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or JsonException or IOException)
        {
            ConnectionWarning = ClosedConnections == null ? "无法检查旧连接，请重新打开受影响的页面" : partial;
        }
    }

    public async Task StopAsync()
    {
        if (tunnel && Alive)
        {
            try { await SetTunnelAsync(false); }
            catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException) { }
        }
        Dispose();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        client.Dispose();
        job?.Dispose();
        if (started)
        {
            try
            {
                if (!child.HasExited && (job == null || !child.WaitForExit(500))) child.Kill();
                child.WaitForExit(2000);
            }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }
        child.Dispose();
        Remove(root);
    }
}

// The controller exposes process names but not Windows PIDs. Keep only Flow's IPv4
// TCP sockets briefly, in memory. An ambiguous port or destination stays unknown.
internal sealed class TcpOwners
{
    const string LocalAddress = "198.18.0.1";
    record Socket(uint Destination, ushort Port, int Pid);
    readonly Queue<(DateTimeOffset Time, Dictionary<ushort, Socket?> Sockets)> history = new();

    [DllImport("iphlpapi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint GetExtendedTcpTable([Out] byte[]? table, ref int size, bool sort,
        int family, int tableClass, int reserved);

    internal void Sample()
    {
        const int AF_INET = 2, TCP_TABLE_OWNER_PID_CONNECTIONS = 4;
        int size = 0;
        byte[]? bytes = null;
        for (int i = 0; i < 3; i++)
        {
            uint status = GetExtendedTcpTable(bytes, ref size, false, AF_INET, TCP_TABLE_OWNER_PID_CONNECTIONS, 0);
            if (status == 0 && bytes != null) { Remember(bytes, DateTimeOffset.UtcNow); return; }
            if (status != 122 || size is < 4 or > 16 * 1024 * 1024) return;
            bytes = new byte[size];
        }
    }

    internal void Remember(ReadOnlySpan<byte> table, DateTimeOffset timestamp)
    {
        // DWORD count followed by MIB_TCPROW_OWNER_PID. Addresses and ports use network byte order.
        Dictionary<ushort, Socket?> sockets = [];
        int count = BinaryPrimitives.ReadInt32LittleEndian(table);
        for (int i = 0; i < count && i < (table.Length - 4) / 24; i++)
        {
            var row = table.Slice(4 + i * 24, 24);
            if (BinaryPrimitives.ReadInt32LittleEndian(row) is not (3 or 5) ||
                BinaryPrimitives.ReadUInt32BigEndian(row[4..]) != 0xc6120001) continue;
            ushort port = BinaryPrimitives.ReadUInt16BigEndian(row[8..]);
            var entry = new Socket(BinaryPrimitives.ReadUInt32BigEndian(row[12..]),
                BinaryPrimitives.ReadUInt16BigEndian(row[16..]), BinaryPrimitives.ReadInt32LittleEndian(row[20..]));
            if (!sockets.TryAdd(port, entry)) sockets[port] = null;
        }
        while (history.Count >= 8 || history.Count > 0 && timestamp - history.Peek().Time > TimeSpan.FromSeconds(8))
            history.Dequeue();
        history.Enqueue((timestamp, sockets));
    }

    internal int? Find(string source, int localPort, string host, int port, DateTimeOffset time)
    {
        if (source != LocalAddress || localPort is < 1 or > 65535 || port == 0 || host == "") return null;
        Socket? found = null;
        foreach (var sample in history)
        {
            if ((time - sample.Time).TotalSeconds is < -2 or > 6 ||
                !sample.Sockets.TryGetValue((ushort)localPort, out var socket)) continue;
            if (socket == null || socket.Pid <= 0 || socket.Port != port ||
                (found != null && found != socket)) return null;
            if (IPAddress.TryParse(host, out var ip))
            {
                if (ip.AddressFamily != AddressFamily.InterNetwork ||
                    BinaryPrimitives.ReadUInt32BigEndian(ip.GetAddressBytes()) != socket.Destination) return null;
            }
            else if (socket.Destination >> 16 != 0xc612) return null; // fake-ip pool only
            found = socket;
        }
        return found?.Pid;
    }
}

// Each pipe has a bounded line buffer. Only recognized DIRECT failures leave this reader.
internal sealed class FailureBuffer
{
    static readonly Regex Warning = new(
        """\Atime="([0-9T:Z.+-]{19,40})" level=warning msg="\[(TCP|UDP)\] dial DIRECT (?:\(match ([a-zA-Z0-9_.:/-]{1,300})\) )?(\[[0-9A-Fa-f:.]+\]|[0-9.]+):([0-9]{1,5})(?:\(([^"\r\n]{1,512})\))? --> (\[[0-9A-Fa-f:.]+\]|[a-zA-Z0-9_.-]{1,254}):([0-9]{1,5}) error: (.+)"\z""",
        RegexOptions.CultureInvariant);
    readonly Queue<(DirectFailure Item, string Source, int SourcePort)> pending = new();

    public async Task DrainAsync(TextReader input)
    {
        var block = new char[4096];
        var line = new char[8192];
        int length = 0;
        try
        {
            int count;
            while ((count = await input.ReadAsync(block.AsMemory()).ConfigureAwait(false)) > 0)
                for (int i = 0; i < count; i++)
                {
                    char c = block[i];
                    if (c == '\n')
                    {
                        if (length is > 0 and <= 8192) Parse(new string(line, 0, length).TrimEnd('\r'));
                        length = 0;
                    }
                    else if (length < line.Length) line[length++] = c;
                    else length = line.Length + 1;
                }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException) { }
    }

    void Parse(string line)
    {
        var match = Warning.Match(line);
        string Field(int index) => match.Groups[index].Value;
        if (!match.Success || !DateTimeOffset.TryParse(Field(1), CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal, out var time) ||
            !ushort.TryParse(Field(5), out var sourcePort) || !ushort.TryParse(Field(8), out var port) || port == 0)
            return;
        string host = Field(7).Trim('[', ']').ToLowerInvariant();
        if (host.Contains(':') && !IPAddress.TryParse(host, out _)) return;
        var failure = new DirectFailure(Guid.NewGuid(), time, host, port, Classify(Field(9)),
            Field(3).TrimEnd('/'), Field(2), Journal.ProcessName(Field(6)), null);
        lock (pending)
        {
            if (pending.Count == 500) pending.Dequeue();
            pending.Enqueue((failure, Field(4), sourcePort));
        }
    }

    public List<DirectFailure> Take(TcpOwners owners)
    {
        List<DirectFailure> result = [];
        lock (pending)
        {
            while (pending.TryDequeue(out var row))
            {
                var item = row.Item;
                int? pid = item.Network == "TCP"
                    ? owners.Find(row.Source, row.SourcePort, item.Host, item.Port, item.Timestamp) : null;
                result.Add(item with { Pid = pid });
            }
        }
        return result;
    }

    static string Classify(string value)
    {
        string error = value.ToLowerInvariant();
        bool Has(params string[] hints) => hints.Any(error.Contains);
        if (Has("dns", "lookup ", "resolve", "no such host", "no ip address", "未知的主机")) return "DNS 解析失败";
        if (Has("refused", "积极拒绝")) return "连接被拒绝";
        if (Has("reset", "forcibly closed", "强迫关闭")) return "连接被重置";
        if (Has("timeout", "timed out", "deadline exceeded", "did not properly respond", "超时", "没有正确答复")) return "连接超时";
        if (Has("network is unreachable", "unreachable network", "无法访问的网络")) return "网络不可达";
        if (Has("no route", "host is unreachable", "unreachable host", "无法访问的主机")) return "主机不可达";
        if (Has("permission denied", "not permitted", "access permissions", "访问权限")) return "权限不足";
        if (Has("canceled", "cancelled", "已取消")) return "连接已取消";
        return "直连失败";
    }
}
