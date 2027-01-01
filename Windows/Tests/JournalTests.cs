using System.Text.Json;

namespace Flow;

internal static class JournalTests
{
    static void Check(bool condition, string reason)
    {
        if (!condition) throw new Exception(reason);
    }

    public static void Run()
    {
        var folder = Directory.CreateTempSubdirectory("Flow 采样 ");
        try { Run(folder.FullName); }
        finally { folder.Delete(true); }
        Console.WriteLine("PASS  Journal, redaction, TCP owners, direct failures, replay and retention");
    }

    static void Run(string folder)
    {
        var time = DateTimeOffset.Parse("2026-12-13T22:31:27+08:00");
        var owners = new TcpOwners();
        // A synthetic Windows TCP table, local 198.18.0.1:51698 to 198.18.0.5:443, PID 1234.
        byte[] table = Convert.FromHexString("01000000 05000000 C6120001 C9F20000 C6120005 01BB0000 D2040000".Replace(" ", ""));
        owners.Remember(table, time.AddSeconds(-5));
        Check(owners.Find("198.18.0.1", 51698, "one.test", 443, time) == 1234, "Tunnel PID");
        Check(owners.Find("198.18.0.1", 51698, "one.test", 80, time) == null, "Conflicting port");
        Check(owners.Find("198.18.0.1", 51698, "one.test", 443, time.AddSeconds(2)) == null, "Stale sample");
        Check(owners.Find("198.18.0.1", 51698, "192.0.2.1", 443, time) == null, "Conflicting IP");

        string log = """
            time="2026-12-13T22:31:27.092202000+08:00" level=warning msg="[TCP] dial DIRECT (match DomainSuffix/example) 198.18.0.1:51698(browser.exe) --> one.test:443 error: connectex: actively refused https://private.example/token"
            """;
        string udp = """
            time="2026-12-13T22:31:28.092202000+08:00" level=warning msg="[UDP] dial DIRECT [::1]:51698 --> [::1]:53 error: dns lookup timeout"
            """;
        var pending = new FailureBuffer();
        string messages = string.Join("\r\n", new string('x', 9000) + log, log.Replace("DIRECT", "PROXY"),
            log.Replace("warning", "info"), log.Replace("one.test", "one.test/private"),
            log.Replace("443", "65536"), log, udp, "");
        pending.DrainAsync(new StringReader(messages)).GetAwaiter().GetResult();
        var stats = JsonSerializer.SerializeToElement(new
        {
            uploadTotal = 5000000000L, downloadTotal = 9876543210L,
            connections = new[]
            {
                new
                {
                    id = "token=private", metadata = new
                    {
                        destinationIP = "192.0.2.3", host = "ONE.TEST", processPath = @"C:\Users\private\App\demo.exe",
                        sourceIP = "198.18.0.1", sourcePort = "51698", network = "tcp", destinationPort = "443"
                    },
                    chains = new[] { "https://private.example/access", "PROXY" }, rule = "DomainSuffix", rulePayload = "example"
                }
            }
        });
        HashSet<Guid> observed = [];
        var sample = Sample.Read(stats, pending, owners, time, observed);
        Check(Sample.Read(stats, pending, owners, time, observed).Connections.Count == 0, "Only transmit new connections");
        Check(sample.Up == 5000000000L && sample.Down == 9876543210L, "Traffic totals");
        Check(sample.Failures.Count == 2 && sample.Failures[0] is { Network: "TCP", Process: "browser.exe", Pid: 1234,
            Port: 443, Reason: "连接被拒绝", Rule: "DomainSuffix/example" }, "Only direct warnings");
        Check(sample.Failures[1] is { Host: "::1", Reason: "DNS 解析失败", Pid: null }, "IPv6 UDP");
        Check(pending.Take(owners).Count == 0, "Each failure delivered once");
        table[24]++;
        owners.Remember(table, time);
        Check(owners.Find("198.18.0.1", 51698, "one.test", 443, time) == null, "Ambiguous PID");
        string payload = JsonSerializer.Serialize(sample);
        Check(!payload.Contains("private") && !payload.Contains("51698") && !payload.Contains("198.18.0.1"), "Safe IPC");
        var journal = new Journal(folder);
        journal.Ingest(JsonSerializer.Deserialize<Sample>(payload)!);
        long version = journal.Version;
        journal.Ingest(sample);
        Check(journal.Version == version && journal.Rows.Count() == 3, "Deduplication");
        var row = journal.Rows.Single(r => r.Level == "info");
        Check(row.Source == "demo.exe" && row.Detail.Contains("192.0.2.3") && row.Detail.Contains("PID 1234")
            && row.Target == "one.test" && row.Detail.Contains("DomainSuffix example"), "Normalized display");
        Check(journal.Rows.First().Message == "[::1]:53", "Time ordering");
        journal.Record(@"订阅 HTTPS://name:private@private.test/path?token=secret https%3A%2F%2Fprivate.test vmess:\/\/private", true);
        journal.Record("应用启动");
        string files = string.Join('\n', Directory.GetFiles(folder).Select(File.ReadAllText));
        Check(!files.Contains("private") && !files.Contains("secret") && !files.Contains("51698"), "Redacted storage");
        File.AppendAllText(Path.Combine(folder, "error.jsonl"), "{}\n{malformed\n");
        var restored = new Journal(folder);
        restored.Ingest(sample);
        Check(restored.Rows.Count() == 5 && restored.Rows.Any(r => r.Message == "应用启动"), "Restore and deduplicate");
        restored.Clear();
        restored.Ingest(sample with { Timestamp = DateTimeOffset.UtcNow });
        Check(!restored.Rows.Any() && !new Journal(folder).Rows.Any(), "Clear suppresses old records");
        var now = DateTimeOffset.UtcNow.AddSeconds(1);
        restored.Ingest(new(0, 0, now,
            Enumerable.Range(0, 510).Select(i => sample.Connections[0] with { Id = Guid.NewGuid(), Host = $"{i}.test" }).ToList(),
            Enumerable.Range(0, 510).Select(i => sample.Failures[0] with { Id = Guid.NewGuid(), Timestamp = now.AddTicks(i) }).ToList()));
        Check(Directory.GetFiles(folder).Length == 3 && Directory.GetFiles(folder, "*.jsonl").All(p => File.ReadLines(p).Count() == 500),
            "Bounded files, no temporary files");
        Check(new Journal(folder).Rows.Count() == 1000, "500 info and 500 errors");
    }
}
