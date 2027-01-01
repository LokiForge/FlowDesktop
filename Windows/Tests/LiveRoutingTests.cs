using System.Net;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Flow;

internal static class LiveRoutingTests
{
    static readonly string[] Targets = ["example.test", "www.example.test"];
    static readonly string[] Controls = ["keep.example.test", "otherexample.test", "always.proxy.test"];

    static void Check(bool ok, string reason)
    {
        if (!ok) throw new Exception(reason);
    }

    public static async Task RunAsync(string root, string binary, string rules)
    {
        var scratch = Directory.CreateDirectory(Path.Combine(root, $"live-{Guid.NewGuid():N}"));
        try
        {
            await FlipAsync(scratch.FullName, binary, rules, "direct", "proxy");
            await FlipAsync(scratch.FullName, binary, rules, "proxy", "direct");
        }
        finally { scratch.Delete(); }
        Console.WriteLine("PASS  Live rule changes, connection isolation and rollback");
    }

    static Page Route(string decision) => new("Copy", "直连",
        [new("example.test", decision), new("keep.example.test", "direct"), new("always.proxy.test", "proxy")]);

    static async Task<Dictionary<string, JsonElement>> ConnectionsAsync(HttpClient api, int expected)
    {
        for (int i = 0; ; i++)
        {
            var data = await api.GetFromJsonAsync<JsonElement>("/connections");
            var list = data.GetProperty("connections");
            var rows = list.ValueKind == JsonValueKind.Null ? new Dictionary<string, JsonElement>() :
                list.EnumerateArray().ToDictionary(row => row.GetProperty("metadata").GetProperty("host").GetString()!);
            if (rows.Count == expected) return rows;
            if (i == 99) throw new Exception($"Expected {expected} live connections, found [{string.Join(", ", rows.Keys)}]");
            await Task.Delay(10);
        }
    }

    static async Task FlipAsync(string root, string binary, string rules, string from, string to)
    {
        var feed = """{"proxies":[{"name":"Loopback","type":"direct"}]}"""u8.ToArray();
        var entry = new Entry(new Feed("Test", "https://example.test/feed"), feed, DateTimeOffset.UtcNow);
        var original = new Library { Entries = [entry], Pages = [Route(from)], ActivePage = "Copy" };
        using var core = new Engine(root, binary, rules);
        var current = await core.StartAsync(original, false);

        // Use only this test's temporary generation. Its HTTP ingress and host
        // mappings last until the first reload. No production listener is needed.
        var path = Directory.EnumerateFiles(root, "config.json", SearchOption.AllDirectories).Single();
        var config = JsonNode.Parse(await File.ReadAllTextAsync(path))!;
        var controller = IPEndPoint.Parse(config["external-controller"]!.GetValue<string>());
        Check(IPAddress.IsLoopback(controller.Address), "Expected a loopback test controller");
        using var api = new HttpClient(new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false })
        {
            BaseAddress = new Uri($"http://{controller}"), Timeout = TimeSpan.FromSeconds(4)
        };
        api.DefaultRequestHeaders.Authorization = new("Bearer", config["secret"]!.GetValue<string>());
        using var server = new TcpListener(IPAddress.Loopback, 0);
        server.Start();
        int destination = ((IPEndPoint)server.LocalEndpoint).Port;
        using var reservation = new TcpListener(IPAddress.Loopback, 0);
        reservation.Start();
        int proxy = ((IPEndPoint)reservation.LocalEndpoint).Port;
        reservation.Stop();
        string[] hosts = [.. Targets, .. Controls];
        config["hosts"] = JsonSerializer.SerializeToNode(hosts.ToDictionary(host => host, _ => "127.0.0.1"));
        config["port"] = proxy;
        using var response = await api.PutAsJsonAsync("/configs?force=true", new { payload = config.ToJsonString() });
        response.EnsureSuccessStatusCode();

        var clients = new List<TcpClient>();
        try
        {
            foreach (var host in hosts)
            {
                var client = new TcpClient();
                clients.Add(client);
                await client.ConnectAsync(IPAddress.Loopback, proxy);
                string target = $"{host}:{destination}";
                string request = $"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n";
                await client.GetStream().WriteAsync(Encoding.ASCII.GetBytes(request));
            }
            var old = await ConnectionsAsync(api, hosts.Length);
            Check(old["always.proxy.test"].GetProperty("chains")[0].GetString() == "Loopback", "Proxy control");
            foreach (var host in Targets)
            {
                Check(old[host].GetProperty("rulePayload").GetString() == "example.test", "Domain suffix match");
                Check(old[host].GetProperty("chains")[0].GetString() == (from == "direct" ? "DIRECT" : "Loopback"),
                    "Original outbound");
            }

            var next = current with { Pages = [Route(to)] };
            // Fail the second provider while keeping every existing node valid.
            var broken = next with { Entries = [entry, entry with { Data = "not a feed"u8.ToArray() }] };
            bool rejected = false;
            try { await core.ReloadAsync(broken, current); }
            catch (Exception ex) when (ex is InvalidDataException or HttpRequestException) { rejected = true; }
            Check(rejected && core.Alive, "Invalid update rejected");
            var restored = await ConnectionsAsync(api, hosts.Length);
            foreach (var host in hosts)
                Check(Id(restored[host]) == Id(old[host]), "Rollback must preserve " + host);

            await core.ReloadAsync(next, current);
            Check(core.ClosedConnections == Targets.Length && core.ConnectionWarning == null, "Selective disconnect");
            var remaining = await ConnectionsAsync(api, Controls.Length);
            foreach (var host in Controls)
                Check(Id(remaining[host]) == Id(old[host]), "Unrelated connection changed for " + host);
            var active = await api.GetFromJsonAsync<JsonElement>("/rules");
            var applied = active.GetProperty("rules").EnumerateArray()
                .Single(rule => rule.GetProperty("payload").GetString() == "example.test");
            Check(applied.GetProperty("proxy").GetString() == to.ToUpperInvariant(), "New outbound");
        }
        finally { foreach (var client in clients) client.Dispose(); }

        static Guid Id(JsonElement row) => row.GetProperty("id").GetGuid();
    }
}
