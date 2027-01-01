namespace Flow;

internal static class EditsTests
{
    static void Check(bool ok, string why)
    {
        if (!ok) throw new Exception("Edits: " + why);
    }

    static void Invalid(Action action)
    {
        try { action(); }
        catch (InvalidDataException) { return; }
        throw new Exception("Invalid operation accepted");
    }

    public static void Run()
    {
        Check(Links.Normalize(" example.org:8443/check?t=42#info ") == "https://example.org:8443/check?t=42",
            "default scheme and fragment");
        Check(Links.Normalize("http://127.0.0.1:80/") == "http://127.0.0.1:80/", "IPv4 with explicit port");
        Check(Links.Normalize("[2001:db8::1]:443/path") == "https://[2001:db8::1]:443/path", "IPv6");
        Check(Links.Normalize("例子.测试") == "https://xn--fsqu00a.xn--0zwm56d", "IDN");
        const string query = "https://example.org/test?q=a%20b&timeout=1&b=1+1&x=%41%42%43%3A+%2B";
        Check(Links.Normalize(query) == query, "query encoding");
        foreach (string bad in new[] { "", "//host", "https://", "http:///path", "file:///etc/hosts",
            "javascript:123", "ftp://example.org", "user:pass@example.org", "https://@example.org",
            "example.org:65536", "example.org:", "example.org:0", "example.org:abc", "[::gg]", "256.1.2.3",
            "127.1", "127.0.0.01", "invalid..org", "-bad.org", "a b", "a\nb", "https://foo\\bar", "a%20b",
            "example.org/%0D", "example.org/%xz", "example.org/" + new string('a', 2048) })
            Invalid(() => Links.Normalize(bad));

        var initial = new Library();
        string first = initial.TestUrl, second = initial.TestUrls[1];
        var legacy = initial with { TestUrl = query };
        Check(Links.All(legacy).SequenceEqual([first, second, query]), "preserve old custom URL");
        var chosen = Links.Edit(initial, "linkChoose", second, "");
        Invalid(() => Links.Edit(chosen, "linkSave", second, first));
        var changed = Links.Edit(chosen, "linkSave", second, "example.org/ping");
        Check(changed.TestUrl == "https://example.org/ping" && chosen.TestUrls[1] == second,
            "replace selected without mutating original");
        var added = Links.Edit(changed, "linkSave", "", query);
        var removed = Links.Edit(added, "linkRemove", first, "");
        Check(removed.TestUrl == query, "nonselected removal");
        var last = Links.Edit(removed, "linkRemove", query, "");
        Check(last.TestUrl == changed.TestUrl && Links.Edit(last, "linkRemove", last.TestUrl, "").TestUrls.Count == 1,
            "fallback and retain last URL");

        var bypass = RuleEdits.Edit(initial, "saveRule", "绕过大陆", "EXAMPLE.org", "proxy");
        Check(initial.Page.Rules.Count == 0 && bypass.Page.Rules.Single() == new Rule("example.org", "proxy"),
            "rule normalization and isolation");
        var copy = RuleEdits.Edit(bypass, "copyPage", "绕过大陆", " Work ", "");
        Check(copy.ActivePage == "绕过大陆" && copy.Pages.Last().Name == "Work" &&
            !ReferenceEquals(copy.Pages.Last().Rules, copy.Page.Rules), "independent inactive copy");
        var active = RuleEdits.Edit(copy, "activatePage", "Work", "", "");
        var updated = RuleEdits.Edit(active, "saveRule", "Work", "https://example.org/path", "direct");
        Check(updated.Page.Rules.Single().Decision == "direct" && active.Page.Rules.Single().Decision == "proxy",
            "update existing rule");
        var renamed = RuleEdits.Edit(updated, "renamePage", "Work", "工作", "");
        var cleared = RuleEdits.Edit(renamed, "removeRule", "工作", "example.org", "");
        Check(cleared.ActivePage == "工作" && cleared.Page.Rules.Count == 0, "rename active and remove");
        Invalid(() => RuleEdits.Edit(cleared, "removePage", "工作", "", ""));
        var switched = RuleEdits.Edit(cleared, "activatePage", "直连", "", "");
        Check(RuleEdits.Edit(switched, "removePage", "工作", "", "").Pages.Count == 3, "delete inactive");
        Invalid(() => RuleEdits.Edit(copy, "copyPage", "全局", "work", ""));
        Invalid(() => RuleEdits.Edit(copy, "renamePage", "Work", "全局", ""));
        Invalid(() => RuleEdits.Edit(copy, "renamePage", "Work", "a\nb", ""));
        Invalid(() => RuleEdits.Edit(copy, "saveRule", "Work", "example.org", "bad"));
        foreach (string name in new[] { "全局", "直连", "绕过大陆" })
        {
            Invalid(() => RuleEdits.Edit(copy, "renamePage", name, "new", ""));
            Invalid(() => RuleEdits.Edit(copy, "removePage", name, "", ""));
            if (name != "绕过大陆")
                Invalid(() => RuleEdits.Edit(copy, "saveRule", name, "example.org", "proxy"));
        }
        var full = new Library();
        for (int i = 0; i < 2000; ++i) full.Page.Rules.Add(new($"{i}.example.org", "direct"));
        Invalid(() => RuleEdits.Edit(full, "saveRule", "绕过大陆", "new.example.org", "proxy"));
        Check(RuleEdits.Edit(full, "saveRule", "绕过大陆", "1.example.org", "proxy").Page.Rules.Count == 2000,
            "replace at limit");
    }
}
