using System.Security.Cryptography;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Unicode;

namespace Flow;

// Called serially by the UI. The session commits an edit before acknowledging its exact bytes.
internal sealed class AgentFiles(string folder)
{
    internal sealed record Edit(Library Library, string Hash);

    // This explicit allow-list keeps subscription URLs, credentials and raw provider data private.
    sealed record Config(string ActivePage, List<Page> Pages, string? SelectedNode = null)
    {
        public static Config From(Library state) =>
            new(state.ActivePage, state.Pages, Selection(state));

        public Library Apply(Library state)
        {
            if (SelectedNode != null && !state.Nodes.Contains(SelectedNode))
                throw new InvalidDataException("找不到指定的节点，请核对节点名称。");

            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var page in Pages)
            {
                if (page == null || string.IsNullOrWhiteSpace(page.Name) || page.Name.Trim() != page.Name
                    || page.Name.Any(char.IsControl) || !names.Add(page.Name))
                    throw new InvalidDataException("规则页名称不得为空、重复或含首尾空格及控制字符。");
                if (page.Mode is not ("绕过大陆" or "全局" or "直连"))
                    throw new InvalidDataException("无法识别分流模式。");
                if (page.Name is "全局" or "直连" && page.Rules.Count > 0)
                    throw new InvalidDataException("全局和直连内置页不可添加规则，请编辑副本。");
                if (page.Rules.Count > 2000)
                    throw new InvalidDataException("每个方案最多可设置 2000 条规则。");
                var targets = new HashSet<string>();
                for (int i = 0; i < page.Rules.Count; i++)
                {
                    var rule = page.Rules[i] ?? throw new JsonException();
                    var normalized = Profile.Normalize(rule.Value, rule.Decision);
                    if (!targets.Add(normalized.Value))
                        throw new InvalidDataException("同一地址只能设置一条分流规则。");
                    page.Rules[i] = normalized;
                }
            }
            foreach (var builtin in new[] { "绕过大陆", "全局", "直连" })
                if (!Pages.Any(p => p.Name == builtin && p.Mode == builtin))
                    throw new InvalidDataException("请保留绕过大陆、全局、直连三个内置页及原有模式。");
            if (!Pages.Any(p => p.Name == ActivePage))
                throw new InvalidDataException("找不到指定的当前规则页。");
            return state with { Selection = SelectedNode ?? state.Selection, ActivePage = ActivePage, Pages = Pages };
        }
    }

    static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        AllowDuplicateProperties = false,
        Encoder = JavaScriptEncoder.Create(UnicodeRanges.All),
        WriteIndented = true
    };
    const int MaxConfig = 4 * 1024 * 1024;
    const string InvalidFile = "config.json 必须是 4 MB 以内的普通文件。";
    readonly string directory = Path.Combine(folder, "Agent");
    string ConfigPath => Path.Combine(directory, "config.json");
    string? seen, accepted, published, problem;

    static string? Selection(Library state) => string.IsNullOrEmpty(state.Selection) ? null : state.Selection;
    static string Digest(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));
    static byte[] Encode<T>(T value) => [.. JsonSerializer.SerializeToUtf8Bytes(value, Json), (byte)'\n'];

    static Config Decode(ReadOnlySpan<byte> data)
    {
        // Windows editors can save UTF-8 with a BOM. Keep it in the accepted file hash.
        if (data.StartsWith("\uFEFF"u8)) data = data[3..];
        return JsonSerializer.Deserialize<Config>(data, Json) ?? throw new JsonException();
    }

    void EnsureDirectory()
    {
        if ((Directory.CreateDirectory(directory).Attributes & FileAttributes.ReparsePoint) != 0)
            throw new InvalidDataException("Agent 目录不能是链接。");
    }

    byte[]? ReadConfig()
    {
        EnsureDirectory();
        try
        {
            if ((File.GetAttributes(ConfigPath) &
                (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                throw new InvalidDataException(InvalidFile);
            using var file = new FileStream(ConfigPath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            if (file.Length > MaxConfig) throw new InvalidDataException(InvalidFile);
            byte[] data = new byte[file.Length];
            file.ReadExactly(data);
            return data;
        }
        catch (FileNotFoundException) { return null; }
    }

    bool Write(string name, byte[] data, string? expected = null)
    {
        EnsureDirectory();
        var temporary = Path.Combine(directory, $"{Guid.NewGuid():N}.tmp");
        try
        {
            using (var file = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                file.Write(data);
            // Recheck after preparing the replacement. Never overwrite a newly created config.
            if (expected != null && (ReadConfig() is not { } current || Digest(current) != expected)) return false;
            File.Move(temporary, Path.Combine(directory, name), name != "config.json" || expected != null);
            return true;
        }
        finally { File.Delete(temporary); }
    }

    public void Publish(Library library, IReadOnlyDictionary<string, int>? delays = null)
    {
        var nodes = library.Nodes.Select(name => new
        {
            name, selected = name == library.Selection,
            delayMS = delays != null && delays.TryGetValue(name, out int delay) ? (int?)delay : null
        });
        Write("nodes.json", Encode(nodes));
        PublishConfig(library, ReadConfig());
    }

    void PublishConfig(Library library, byte[]? current)
    {
        var data = Encode(Config.From(library));
        var next = Digest(data);
        string? hash = current == null ? null : Digest(current);
        if (current != null && hash != accepted)
        {
            // Offline or concurrent edits belong to Pending, even if malformed.
            try
            {
                if (hash != next && !Encode(Decode(current)).AsSpan().SequenceEqual(data)) return;
            }
            catch (JsonException) { return; }
        }
        else if (current == null || published != next)
        {
            if (data.Length > MaxConfig) throw new InvalidDataException(InvalidFile);
            if (!Write("config.json", data, hash)) return;
            hash = next;
        }
        accepted = seen = hash;
        published = next;
        problem = null;
    }

    public Edit? Pending(Library library)
    {
        var data = ReadConfig();
        if (data == null)
        {
            PublishConfig(library, null);
            return null;
        }
        var hash = Digest(data);
        if (hash == seen) return null;
        seen = hash;
        try { return new Edit(Decode(data).Apply(library), hash); }
        catch (JsonException) { throw new InvalidDataException("config.json 格式或字段错误，仍使用原配置。"); }
    }

    public void Accept(Edit edit)
    {
        accepted = seen = edit.Hash;
        published = Digest(Encode(Config.From(edit.Library)));
        problem = null;
    }

    public void Reject(Exception error) =>
        problem = error is InvalidDataException ? error.Message : "文件读取或应用失败。";

    public void Status(Library library, bool connected, bool running = true) =>
        Write("status.json", Encode(new
        {
            timestamp = DateTime.UtcNow, running, connected, activePage = library.ActivePage,
            selectedNode = Selection(library), appliedSHA256 = accepted, error = problem
        }));
}
