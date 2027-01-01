using System.Text.Json;
using System.Text.Json.Serialization;

namespace Flow;

internal record Entry(Feed Feed, byte[] Data, DateTimeOffset Updated, int Count = 0);

internal record Library
{
    public List<Entry> Entries { get; init; } = [];
    public List<Page> Pages { get; init; } = [
        new("绕过大陆", "绕过大陆", []), new("全局", "全局", []), new("直连", "直连", [])
    ];
    public string ActivePage { get; init; } = "绕过大陆";
    [JsonIgnore] public Page Page => Pages.Single(p => p.Name == ActivePage);
    public string Selection { get; init; } = "";
    public List<string> Nodes { get; init; } = [];
    public int Hours { get; init; } = 12;
    public List<string> TestUrls { get; init; } = ["https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"];
    public string TestUrl { get; init; } = "https://www.gstatic.com/generate_204";

    public async Task<Library> UpdateAsync(List<Feed> feeds, HashSet<string> refresh, CancellationToken token)
    {
        if (feeds.Count > 32) throw new InvalidDataException("最多可添加 32 个订阅。");
        var result = new List<Entry>();
        long total = 0;
        foreach (var feed in feeds)
        {
            var entry = Entries.Find(e => e.Feed == feed);
            if (entry == null || refresh.Contains(feed.Url))
            {
                var bytes = await Feeds.DownloadAsync(feed, token);
                entry = new Entry(feed, bytes, DateTimeOffset.UtcNow);
            }
            total += entry.Data.Length;
            if (total > 20 * 1024 * 1024) throw new InvalidDataException("所有订阅合计不能超过 20 MB。");
            result.Add(entry);
        }
        return this with { Entries = result };
    }
}

#if WINDOWS
internal static class Storage
{
    public static readonly string Root = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "cn.astation.mihomo", "Flow");
    static readonly string FileName = Path.Combine(Root, "library.dat");

    public static Library Load()
    {
        Directory.CreateDirectory(Root);
        if (!File.Exists(FileName)) return new Library();
        var bytes = System.Security.Cryptography.ProtectedData.Unprotect(File.ReadAllBytes(FileName), null,
            System.Security.Cryptography.DataProtectionScope.CurrentUser);
        return JsonSerializer.Deserialize<Library>(bytes) ?? throw new InvalidDataException();
    }

    public static void Save(Library state)
    {
        var bytes = System.Security.Cryptography.ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(state),
            null, System.Security.Cryptography.DataProtectionScope.CurrentUser);
        var temporary = Path.Combine(Root, $"{Guid.NewGuid():N}.tmp");
        try
        {
            File.WriteAllBytes(temporary, bytes);
            File.Move(temporary, FileName, true);
        }
        finally { File.Delete(temporary); }
    }
}
#endif
