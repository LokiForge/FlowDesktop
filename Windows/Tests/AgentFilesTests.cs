using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace Flow;

internal static class AgentFilesTests
{
    static void Check(bool success, string reason)
    {
        if (!success) throw new Exception("Agent files: " + reason);
    }

    public static void Run()
    {
        var root = Directory.CreateTempSubdirectory("Flow Agent 测试 ");
        try { RoundTrip(root.FullName); }
        finally { root.Delete(true); }
    }

    static void RoundTrip(string root)
    {
        var state = new Library
        {
            Selection = "甲",
            Nodes = ["甲", "乙", "丙"],
            Entries = [new Entry(new("private", "https://example.test/secret"), "hidden"u8.ToArray(),
                DateTimeOffset.UtcNow)]
        };
        var files = new AgentFiles(root);
        string path = Path.Combine(root, "Agent", "config.json");
        JsonNode Read(string file) => JsonNode.Parse(File.ReadAllBytes(Path.Combine(root, "Agent", file)))!;
        string Digest() => Convert.ToHexStringLower(SHA256.HashData(File.ReadAllBytes(path)));
        JsonNode Status()
        {
            files.Status(state, true);
            return Read("status.json");
        }

        files.Publish(state, new Dictionary<string, int> { ["甲"] = 28, ["乙"] = 0 });
        var nodes = Read("nodes.json");
        Check(nodes[0]!["selected"]!.GetValue<bool>() && nodes[0]!["delayMS"]!.GetValue<int>() == 28
            && nodes[1]!["delayMS"]!.GetValue<int>() == 0 && nodes[2]!["delayMS"] == null, "delay export");
        var original = Read("config.json");
        var hash = Digest();
        Check(original.AsObject().Count == 3 && original["selectedNode"]!.ToString() == "甲"
            && original["activePage"]!.ToString() == "绕过大陆" && original["pages"]!.AsArray().Count == 3,
            "editable schema");
        Check(!new[] { "private", "secret", "https", "hidden", "乙" }.Any(File.ReadAllText(path).Contains),
            "private data or unselected nodes exported");
        Check(files.Pending(state) == null && Status()["appliedSHA256"]!.ToString() == hash, "initial state");

        void Invalid(string text)
        {
            File.WriteAllText(path, text);
            try { files.Pending(state); throw new Exception("Malformed config accepted"); }
            catch (InvalidDataException ex) { files.Reject(ex); }
            files.Publish(state);
            var status = Status();
            Check(File.ReadAllText(path) == text && status["error"] != null &&
                status["appliedSHA256"]!.ToString() == hash, "invalid edit lost or acknowledged");
            Check(files.Pending(state) == null, "repeated invalid edit");
        }
        void InvalidEdit(Action<JsonNode> edit)
        {
            var next = original.DeepClone();
            edit(next);
            Invalid(next.ToJsonString());
        }

        Invalid("{");
        Invalid("null");
        Invalid(original.ToJsonString().Insert(1, "\"activePage\":\"直连\","));
        InvalidEdit(n => n["selectdNode"] = "typo");
        InvalidEdit(n => n["selectedNode"] = "unknown");
        InvalidEdit(n => n["activePage"] = "missing");
        InvalidEdit(n => n["pages"] = null);
        InvalidEdit(n => n["pages"]!.AsArray().RemoveAt(2));
        InvalidEdit(n => n["pages"]![0]!["mode"] = "直连");
        InvalidEdit(n => n["pages"]![0]!["typo"] = true);
        InvalidEdit(n => n["pages"]![0]!["rules"] = null);
        InvalidEdit(n => n["pages"]![0]!["rules"] = JsonNode.Parse("[null]"));
        InvalidEdit(n => n["pages"]![0]!["rules"] = JsonNode.Parse("""
            [{"value":"EXAMPLE.test","decision":"proxy"},{"value":"example.test","decision":"direct"}]
            """));
        InvalidEdit(n => n["pages"]![0]!["rules"] = JsonNode.Parse("""
            [{"value":"example.test","decision":"proxy","other":1}]
            """));
        InvalidEdit(n => n["pages"]![1]!["rules"] = JsonNode.Parse("""
            [{"value":"example.test","decision":"proxy"}]
            """));
        InvalidEdit(n => n["pages"]!.AsArray().Add(n["pages"]![0]!.DeepClone()));

        File.WriteAllBytes(path, new byte[4 * 1024 * 1024 + 1]);
        try { files.Pending(state); throw new Exception("Oversized config accepted"); }
        catch (InvalidDataException) { }
        var edited = original.DeepClone();
        edited["pages"]!.AsArray().Add(JsonNode.Parse("""
            {"name":"工作","mode":"直连","rules":[{"value":"EXAMPLE.test","decision":"proxy"}]}
            """));
        edited["activePage"] = "工作";
        edited["selectedNode"] = "乙";
        File.WriteAllText(path, edited.ToJsonString(), new UTF8Encoding(true));
        hash = Digest();
        files = new AgentFiles(root);
        files.Publish(state);
        Check(Digest() == hash && Status()["appliedSHA256"] == null, "offline edit overwritten or acknowledged");
        var pending = files.Pending(state)!;
        Check(pending.Library.Selection == "乙" && pending.Library.ActivePage == "工作" &&
            pending.Library.Page.Rules.Single() == new Rule("example.test", "proxy") &&
            pending.Library.Entries == state.Entries && state.Pages.Count == 3, "draft isolation and normalization");
        files.Accept(pending);
        state = pending.Library;
        files.Publish(state);
        Check(Digest() == hash && Status()["appliedSHA256"]!.ToString() == hash &&
            Status()["error"] == null && files.Pending(state) == null, "preserve accepted raw bytes and BOM");

        edited.AsObject().Remove("selectedNode");
        edited["activePage"] = "全局";
        File.WriteAllText(path, edited.ToJsonString());
        var candidate = files.Pending(state)!;
        Check(candidate.Library.Selection == "乙", "preserve omitted selection");
        files.Reject(new IOException("private error"));
        files.Publish(state);
        var failed = Status();
        Check(failed["appliedSHA256"]!.ToString() == hash && failed["activePage"]!.ToString() == "工作"
            && !failed["error"]!.ToString().Contains("private"), "rollback and error redaction");

        File.WriteAllText(path, edited.ToJsonString() + "\n");
        var first = files.Pending(state)!;
        File.WriteAllText(path, original.ToJsonString());
        files.Accept(first);
        files.Publish(first.Library);
        Check(files.Pending(first.Library)?.Library.Selection == "甲", "newer concurrent edit overwritten");
        File.Delete(path);
        Check(files.Pending(state) == null && Status()["appliedSHA256"]!.ToString() == Digest(), "regenerate");
        state = new Library();
        files.Publish(state);
        files.Status(state, false, false);
        var stopped = Read("status.json");
        Check(!stopped["running"]!.GetValue<bool>() && !stopped["connected"]!.GetValue<bool>()
            && Read("config.json")["selectedNode"] == null && Read("nodes.json").AsArray().Count == 0,
            "empty selection and shutdown");
    }
}
