using System.Text.Json;

namespace Flow;

internal static class RoutingChangeTests
{
    static readonly DateTimeOffset SwitchTime = DateTimeOffset.UnixEpoch.AddMinutes(1);

    static JsonElement Connection(string host = "", string ip = "", bool direct = true,
        string sniffHost = "", int seconds = -1) => JsonSerializer.SerializeToElement(new
        {
            start = SwitchTime.AddSeconds(seconds),
            metadata = new { host, destinationIP = ip, sniffHost },
            chains = direct ? new[] { "DIRECT" } : new[] { "Loopback", "PROXY" }
        });

    static void Check(bool ok, string reason)
    {
        if (!ok) throw new Exception("Route change: " + reason);
    }

    public static void Run()
    {
        var page = new Page("Work", "绕过大陆", [
            new("192.0.2.128/26", "direct"), new("keep.example.test", "direct")
        ]);
        var next = page with { Rules = [
            .. page.Rules, new("example.test", "proxy"), new("192.0.2.128/25", "proxy"),
            new("2001:db8:8000::/33", "proxy"), new("2001:db8::1", "proxy"),
            new("198.51.100.5", "proxy")
        ] };
        var change = RoutingChange.Between(page, next)!;
        bool Reset(JsonElement row) => change.NeedsReconnect(row, SwitchTime);
        Check(Reset(Connection("Example.TEST.")), "root domain");
        Check(Reset(Connection(sniffHost: "cdn.example.test")), "sniffed subdomain");
        Check(!Reset(Connection("example.test", sniffHost: "outside.test")), "sniffed name precedence");
        Check(!Reset(Connection("badexample.test")), "require label boundary");
        Check(!Reset(Connection("example.test", direct: false)), "already using intended route");
        Check(!Reset(Connection("www.keep.example.test", "192.0.2.200")), "domain before IP");
        foreach (var ip in new[] { "192.0.2.192", "192.0.2.255", "198.51.100.5", "2001:db8::1", "2001:db8:8000::1" })
            Check(Reset(Connection(ip: ip)), ip);
        foreach (var ip in new[] { "192.0.2.127", "192.0.2.191", "198.51.100.6", "2001:db8::2", "2001:db8:7fff::1", "" })
            Check(!Reset(Connection(ip: ip)), ip);

        var remove = RoutingChange.Between(next, page)!;
        Check(remove.NeedsReconnect(Connection("example.test", direct: false), SwitchTime), "removed override");
        Check(!remove.NeedsReconnect(Connection("example.test", seconds: 1), SwitchTime), "fresh rule set match");
        Check(RoutingChange.Between(page, page with { Name = "Copy" }) == null, "rename");
        var global = page with { Mode = "全局" };
        var direct = page with { Mode = "直连" };
        Check(RoutingChange.Between(direct, global)!.NeedsReconnect(Connection("outside.test"), SwitchTime),
            "new default");
        Check(!RoutingChange.Between(direct, global)!.NeedsReconnect(Connection("keep.example.test"), SwitchTime),
            "unchanged manual exception");
        Console.WriteLine("PASS  Domain, IP, IPv6, longest prefix, override removal and mode changes");
    }
}
