using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Flow;

static Entry Sample(string name)
{
    string links = $"vless://00000000-0000-4000-8000-000000000000@127.0.0.1:9443?security=tls&type=tcp#{name}\n" +
        "hysteria2://example@127.0.0.1:9444?sni=example.test#Beta";
    byte[] data = Encoding.ASCII.GetBytes(Convert.ToBase64String(Encoding.UTF8.GetBytes(links)));
    return new(new(name, $"https://example.test/{name}"), data, DateTimeOffset.UtcNow);
}

static void Check(bool ok, string reason)
{
    if (!ok) throw new Exception(reason);
}

ProfileTests.Run();
RoutingChangeTests.Run();
JournalTests.Run();
AgentFilesTests.Run();
EditsTests.Run();
Console.WriteLine("PASS  Windows journal, direct failures, Agent files and hashes");
Console.WriteLine("PASS  Rules, subscriptions, mock HTTP and SQLite");
var root = Directory.CreateTempSubdirectory("Flow 测试 ");
try
{
    string binary = Path.GetFullPath(args[0]);
    string rules = Path.GetFullPath(args[1]);
    Library draft = new() { Entries = [Sample("Alpha")], Selection = "Beta" };
    draft.Page.Rules.Add(new Rule("example.org", "proxy"));
    var initial = JsonSerializer.Deserialize<Library>(JsonSerializer.Serialize(draft))!;
    Check(initial.Page.Rules.SequenceEqual(draft.Page.Rules), "Settings round trip");
    await RuleProviderTests.RunAsync(root.FullName, binary, rules, initial);
    await LiveRoutingTests.RunAsync(root.FullName, binary, rules);
    await using (var host = new TunnelHost(new Engine(root.FullName, binary, rules), false))
    {
        using var wire = new MemoryStream();
        await Wire.WriteAsync(wire, new Request("apply", CorePlan.From(initial)), default);
        Check(!Encoding.UTF8.GetString(wire.ToArray()).Contains("example.test"), "No subscription endpoints in IPC");
        wire.Position = 0;
        var reply = await host.HandleAsync(await Wire.ReadAsync<Request>(wire, default));
        Check(reply.Apply(initial).Selection == "Beta", "IPC start");
        await host.HandleAsync(new("select", Value: "Alpha"));
        Check((await host.HandleAsync(new("sample"))).Stats is { Up: 0, Down: 0 }, "IPC sample");
        var changed = RuleEdits.Edit(initial, "saveRule", initial.ActivePage, "example.org", "direct");
        var applied = await host.HandleAsync(new("apply", CorePlan.From(changed)));
        Check(applied.ClosedConnections == 0 && applied.ConnectionWarning == null, "No connections is a valid snapshot");
        using var result = new MemoryStream();
        await Wire.WriteAsync(result, applied, default);
        result.Position = 0;
        var decoded = await Wire.ReadAsync<Reply>(result, default);
        Check(decoded.ClosedConnections == 0 && decoded.Apply(changed).Page.Rules.Single().Decision == "direct", "IPC rule status");
        var same = await host.HandleAsync(new("apply", CorePlan.From(changed)));
        Check(same.ClosedConnections == null && same.ConnectionWarning == null, "No stale feedback");
        await host.HandleAsync(new("stop"));
    }
    Console.WriteLine("PASS  Offline service protocol, selection and cleanup");
    using (var core = new Engine(root.FullName, binary, rules))
    {
        var first = await core.StartAsync(initial, false);
        Check(first.Nodes.SequenceEqual(["Alpha", "Beta"]) && first.Selection == "Beta", "Select on startup");
        Check(first.Entries[0].Count == 2 && await core.TotalsAsync() == (0, 0), "Offline state");
        await core.SelectAsync("Alpha");
        var next = first with { Selection = "Alpha", Entries = [Sample("Alpha"), Sample("Gamma")] };
        var result = await core.ReloadAsync(next, first);
        Check(result.Nodes.SequenceEqual(["Alpha", "Beta", "[2] Gamma", "[2] Beta"]), "Order and prefix");
        var bad = next with { Entries = [Sample("Delta"), Sample("invalid") with { Data = "not a feed"u8.ToArray() }] };
        bool failed = false;
        try { await core.ReloadAsync(bad, result); }
        catch (Exception ex) when (ex is InvalidDataException or HttpRequestException) { failed = true; }
        Check(failed && core.Alive, "Missing subscription rejected");
        await core.SelectAsync("[2] Gamma");
        var direct = await core.ReloadAsync(result with { ActivePage = "直连" }, result);
        Check(direct.Selection == result.Selection, "Restore selector");
        await core.StopAsync();
        Check(!core.Alive, "Core terminated");
    }
    Check(!root.EnumerateFileSystemInfos().Any(), "Temporary runtime cleanup");
    Console.WriteLine("PASS  Offline core, selection, reload, rollback, cleanup");

    var path = root.FullName;
    File.WriteAllBytes(Path.Combine(path, "feed-0.txt"), initial.Entries.Single().Data);
    string config = Path.Combine(path, "test.json");
    foreach (var page in initial.Pages)
    {
        File.WriteAllText(config, Profile.Build(1, page, true, "127.0.0.1:43111", "temporary-test", rules));
        using var check = new Process
        {
            StartInfo = new ProcessStartInfo(binary)
            {
                ArgumentList = { "-t", "-d", path, "-f", config },
                WorkingDirectory = path, UseShellExecute = false, RedirectStandardOutput = true
            }
        };
        foreach (var key in check.StartInfo.Environment.Keys.Where(k => k.StartsWith("CLASH_")).ToArray())
            check.StartInfo.Environment.Remove(key);
        check.StartInfo.Environment.Remove("SKIP_SAFE_PATH_CHECK");
        check.StartInfo.Environment["SAFE_PATHS"] = Profile.SafePaths(rules);
        check.Start();
        await check.StandardOutput.BaseStream.CopyToAsync(Stream.Null);
        await check.WaitForExitAsync();
        Check(check.ExitCode == 0, "Mihomo -t " + page.Mode);
    }
    Console.WriteLine("PASS  Mihomo -t for all three TUN configurations (no TUN started)");
}
finally { root.Delete(recursive: true); }
