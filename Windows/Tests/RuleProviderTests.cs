using System.Text.Json;

namespace Flow;

internal static class RuleProviderTests
{
    static void Check(bool ok, string reason)
    {
        if (!ok) throw new Exception(reason);
    }

    static async Task RejectAsync(Func<Task> action, string reason)
    {
        try { await action(); }
        catch (InvalidDataException) { return; }
        throw new Exception(reason);
    }

    static void TestRuleTable()
    {
        var page = new Page("副本", "直连", [new("mixamo.com", "proxy")]);
        var domain = new { type = "DomainSuffix", payload = "mixamo.com", proxy = "PROXY" };
        var match = new { type = "Match", payload = "", proxy = "DIRECT" };
        JsonElement Table(params object[] rows) => JsonSerializer.SerializeToElement(new { rules = rows });
        Engine.VerifyRules(page, Table(domain, match));
        foreach (var bad in new[]
        {
            Table(domain), Table(match, domain),
            Table(domain with { proxy = "DIRECT" }, match),
            Table(domain with { payload = "other.test" }, match),
            Table(domain with { type = "Domain" }, match),
            Table(new { domain.type, domain.payload, domain.proxy, extra = new { disabled = true } }, match)
        })
        {
            try { Engine.VerifyRules(page, bad); }
            catch (InvalidDataException) { continue; }
            throw new Exception("Wrong, incomplete or disabled rules were accepted");
        }
    }

    public static async Task RunAsync(string root, string binary, string rules, Library fixture)
    {
        TestRuleTable();
        var bundled = Directory.CreateDirectory(Path.Combine(root, "安装规则"));
        try
        {
            foreach (string name in Profile.LocalRules)
                File.Copy(Profile.RulePath(rules, name), Profile.RulePath(bundled.FullName, name));
            var bypass = fixture with { ActivePage = "绕过大陆" };
            string domain = Profile.RulePath(bundled.FullName, "cn-domain");
            File.Delete(domain);
            using var core = new Engine(root, binary, bundled.FullName);
            var direct = await core.StartAsync(fixture with { ActivePage = "直连" }, false);
            string runtime = Directory.GetDirectories(root, "run-*").Single();
            Check(!Directory.Exists(Path.Combine(runtime, "rules")), "Rules must be read from the installed files");
            await RejectAsync(() => core.ReloadAsync(bypass, direct), "Missing rule file accepted");
            File.WriteAllText(domain, "");
            await RejectAsync(() => core.ReloadAsync(bypass, direct), "Empty rule file accepted");
            Check(core.Alive, "Preflight error must keep the previous engine running");

            // A corrupt, nonempty MRS can pass file checks and still load zero rules.
            File.WriteAllText(domain, "broken");
            File.Delete(Directory.GetFiles(runtime, "config.json", SearchOption.AllDirectories).Single());
            await RejectAsync(() => core.ReloadAsync(bypass, direct), "Empty provider accepted");
            Check(core.Alive, "Rollback must survive deletion of the old configuration");
            var current = Directory.GetFiles(runtime, "config.json", SearchOption.AllDirectories).Single();
            using var restored = JsonDocument.Parse(File.ReadAllText(current));
            Check(restored.RootElement.GetProperty("rules")[0].GetString() == "MATCH,DIRECT",
                "Wrong rule after rollback");
            using var failed = new Engine(root, binary, bundled.FullName);
            await RejectAsync(() => failed.StartAsync(bypass, false), "Initial empty provider accepted");
            Check(!failed.Alive, "Rejected startup must stop the child process");

            File.Copy(Profile.RulePath(rules, "cn-domain"), domain, overwrite: true);
            var result = await core.ReloadAsync(bypass, direct);
            Check(result.Page.Mode == "绕过大陆" && core.Alive, "Reload after repairing the rules");
        }
        finally { bundled.Delete(recursive: true); }
        Console.WriteLine("PASS  Installed rules, controller checks, failed startup and verified rollback");
    }
}
