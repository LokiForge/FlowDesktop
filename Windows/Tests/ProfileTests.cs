using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Flow;

internal static class ProfileTests
{
    const string Local = "127.0.0.1:43111";

    static void Assert(bool condition, string reason)
    {
        if (!condition) throw new Exception(reason);
    }

    static void Reject(Action action)
    {
        try { action(); }
        catch (InvalidDataException) { return; }
        throw new Exception("Unexpected success");
    }

    public static void Run()
    {
        foreach (var (input, expected) in new[]
        {
            ("  HTTPS://Codex.Example.cn.:443/test?t=secret\n", "codex.example.cn"),
            ("例子.中国", "xn--fsqu00a.xn--fiqs8s"),
            ("203.0.113.122/32", "203.0.113.122"),
            ("10.1.255.255/17", "10.1.128.0/17"),
            ("0.0.0.0/0", "0.0.0.0/0"),
            ("https://[2001:db8::1]:443/path", "2001:db8::1"),
            ("2001:0db8::1/128", "2001:db8::1"),
            ("2001:db8:ffff:ffff::1/33", "2001:db8:8000::/33")
        })
            Assert(Profile.Normalize(input, "proxy") == new Rule(expected, "proxy"), input);

        foreach (var bad in new[] { "", ".", "..", "127.1", "010.0.0.1", "256.0.0.1", "10.0.0.1/33", "::1/129",
            "::1%", "1.1.1.1/1/2", "https://user@host.com", "a..b", "example.com/2", "example.com:443",
            "a.com,DIRECT", "evil\nhost.cn", "-abc.de", "a-.b", "*.com", "127.0.0.1\0a", new string('a', 64) + ".cn" })
            Reject(() => Profile.Normalize(bad, "direct"));

        var page = new Page("绕过大陆", "绕过大陆", [
            new("203.0.113.0/24", "direct"), new("example.cn", "direct"), new("203.0.113.122", "proxy"),
            new("codex.example.cn", "proxy"), new("2001:db8::1", "direct")
        ]);
        var directory = Path.Combine(AppContext.BaseDirectory, "core", "rules");
        var config = JsonSerializer.Deserialize<JsonElement>(Profile.Build(2, page, true, Local, "test", directory));
        var rules = config.GetProperty("rules").Deserialize<string[]>()!;
        Assert(rules.Take(5).SequenceEqual(new[] {
            "DOMAIN-SUFFIX,codex.example.cn,PROXY", "DOMAIN-SUFFIX,example.cn,DIRECT",
            "IP-CIDR6,2001:db8::1/128,DIRECT,no-resolve", "IP-CIDR,203.0.113.122/32,PROXY,no-resolve",
            "IP-CIDR,203.0.113.0/24,DIRECT,no-resolve" }), "Custom rule precedence");
        Assert(rules.Contains("DOMAIN-SUFFIX,cn,DIRECT") && rules[^1] == "MATCH,PROXY", "Bypass defaults");
        var providers = config.GetProperty("rule-providers");
        Assert(providers.EnumerateObject().Count() == 4, "Offline rules");
        string[] files = ["private-domain", "private-ip", "cn-domain", "cn-ip"];
        foreach (string name in files)
            Assert(providers.GetProperty(name).GetProperty("path").GetString() == Path.Combine(directory, name + ".mrs"),
                "Installed rule path");
        Assert(Profile.SafePaths(directory).Split(Path.PathSeparator).SequenceEqual(
            files.Select(name => Path.Combine(directory, name + ".mrs"))), "Grant only the bundled rule files");
        Reject(() => Profile.SafePaths("relative"));
        Reject(() => Profile.SafePaths(directory + Path.PathSeparator + Path.GetTempPath()));
        Assert(config.GetProperty("tun").GetProperty("enable").GetBoolean(), "Tunnel");
        Assert(!config.GetProperty("allow-lan").GetBoolean() && !config.TryGetProperty("mixed-port", out _)
            && config.GetProperty("secret").GetString() == "test"
            && config.GetProperty("external-controller").GetString() == Local, "Private controller");
        Assert(config.GetProperty("proxy-providers").GetProperty("feed-1").GetProperty("override")
            .GetProperty("additional-prefix").GetString() == "[2] ", "Multiple subscriptions");
        foreach (var mode in new[] { "直连", "全局" })
        {
            var copy = new Page("Copy", mode, [new("example.org", "proxy")]);
            var cfg = JsonSerializer.Deserialize<JsonElement>(Profile.Build(1, copy, false, Local, "test", directory));
            Assert(cfg.GetProperty("rules")[1].GetString() == (mode == "直连" ? "MATCH,DIRECT" : "MATCH,PROXY"), mode);
            Assert(!cfg.GetProperty("rule-providers").EnumerateObject().Any(), "Unused providers");
            Assert(!cfg.GetProperty("tun").GetProperty("enable").GetBoolean()
                && !cfg.GetProperty("dns").GetProperty("enable").GetBoolean(), "Offline mode");
        }
        Reject(() => Profile.Build(1, page, true, "0.0.0.0:1234", "test", directory));
        Reject(() => Profile.Build(1, page, true, Local, "", directory));
        Reject(() => Profile.Build(33, page, true, Local, "test", directory));
        page.Rules.Add(new("EXAMPLE.CN.", "proxy"));
        Reject(() => Profile.Build(1, page, true, Local, "test", directory));
        TestFeeds();
        TestDatabase();
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport("winsqlite3.dll")]
    static extern int sqlite3_exec(nint db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql,
        nint callback, nint context, nint error);

    static void TestDatabase()
    {
        // Exercise the same read-only import calls against the host SQLite library during cross-build tests.
        if (!OperatingSystem.IsWindows())
        {
            string library = OperatingSystem.IsMacOS() ? "/usr/lib/libsqlite3.dylib" : "libsqlite3.so.0";
            nint handle = NativeLibrary.Load(library);
            NativeLibrary.SetDllImportResolver(typeof(Feeds).Assembly,
                (name, _, _) => name == "winsqlite3.dll" ? handle : 0);
        }
        var folder = Directory.CreateTempSubdirectory("flow-db-");
        try
        {
            string path = Path.Combine(folder.FullName, "测试.db");
            Reject(() => Feeds.Import(path));
            Assert(!File.Exists(path), "Import must not create a missing database");
            const string sql = """
                CREATE TABLE SubItem(Remarks, Url, UserAgent, Enabled, Sort);
                INSERT INTO SubItem VALUES ('乙','https://example.test/b',NULL,1,2),
                    ('甲',' https://example.test/a ','client/1',1,1),('duplicate','https://example.test/a',NULL,1,3),
                    ('disabled','https://example.test/c',NULL,0,0),('insecure','http://example.test/d',NULL,1,0);
                """;
            Assert(Feeds.Sqlite.sqlite3_open_v2(path, out var db, 2 | 4, 0) == 0, "Create test database");
            try { Assert(sqlite3_exec(db, sql, 0, 0, 0) == 0, "Populate test database"); }
            finally { Feeds.Sqlite.sqlite3_close(db); }
            var snapshot = File.ReadAllBytes(path);
            var imported = Feeds.Import(path);
            Assert(imported.SequenceEqual(new[] { new Feed("甲", "https://example.test/a", "client/1"),
                new Feed("乙", "https://example.test/b") }), "Enabled, unique, secure subscriptions in order");
            Assert(snapshot.SequenceEqual(File.ReadAllBytes(path)), "Unchanged subscription database");
        }
        finally { folder.Delete(recursive: true); }
    }

    static void TestFeeds()
    {
        foreach (var url in new[] { "http://example.test/f", "file:///tmp/file", "https://u:p@example.test",
            "https://example.test:65536", "https:///empty" })
            Reject(() => Feeds.Create("", url));
        string link = "https://example.test/ok?t=secret";
        Reject(() => Feeds.Create("", link, "test\r\nOther: bad"));
        Assert(Feeds.Create(link, link).Name == "example.test", "Don't show URL as feed name");

        using var client = new HttpClient(new Stub());
        byte[] Fetch(string path) => Feeds.DownloadAsync(Feeds.Create("", $"https://example.test/{path}?t=secret", "client/1"),
            client, CancellationToken.None).GetAwaiter().GetResult();
        Assert(Fetch("ok").SequenceEqual("test"u8.ToArray()), "Feed data unchanged");
        Assert(Fetch("redirect").SequenceEqual("test"u8.ToArray()), "Relative HTTPS redirect");
        foreach (var path in new[] { "forbidden", "large", "html", "empty", "network", "downgrade" })
        {
            try { Fetch(path); throw new Exception($"Unexpected success: {path}"); }
            catch (Exception ex) when (ex is IOException or InvalidDataException)
            {
                Assert(!ex.Message.Contains("secret") && !ex.Message.Contains("example.test"), "Error redaction");
                if (path == "forbidden") Assert(ex.Message.Contains("403"), "HTTP status");
            }
        }
    }

    sealed class Stub : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Assert(request.Headers.UserAgent.ToString() == "client/1", "User agent");
            var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("test") };
            switch (request.RequestUri!.AbsolutePath)
            {
                case "/forbidden": response.StatusCode = HttpStatusCode.Forbidden; break;
                case "/large": response.Content.Headers.ContentLength = 9_000_000; break;
                case "/html": response.Content = new StringContent(" \n<html>"); break;
                case "/empty": response.Content = new StringContent(" "); break;
                case "/network": throw new HttpRequestException(request.RequestUri.ToString());
                case "/redirect":
                case "/downgrade":
                    response.StatusCode = HttpStatusCode.Found;
                    response.Headers.Location = request.RequestUri.AbsolutePath == "/redirect"
                        ? new Uri("/ok", UriKind.Relative) : new Uri("http://example.test/ok");
                    break;
            }
            return Task.FromResult(response);
        }
    }
}
