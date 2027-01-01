using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;

namespace Flow;

public sealed record Feed(string Name, string Url, string Agent = "")
{
    public override string ToString() => Name;
}

public static class Feeds
{
    const int Limit = 8 * 1024 * 1024;
    static readonly HttpClient Client = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false, UseCookies = false, AutomaticDecompression = DecompressionMethods.All,
        ConnectTimeout = TimeSpan.FromSeconds(15), PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    });

    static bool Accepts(Uri url) => url.Scheme == Uri.UriSchemeHttps && url.Host != ""
        && url.UserInfo == "" && url.Port is > 0 and <= 65535;

    public static Feed Create(string name, string url, string agent = "")
    {
        url = url?.Trim() ?? "";
        if (url.Any(char.IsControl) || !Uri.TryCreate(url, UriKind.Absolute, out var uri) || !Accepts(uri))
            throw new InvalidDataException("请输入有效的 HTTPS 订阅链接。");
        name = name?.Trim() ?? "";
        if (name.Length == 0 || name.Contains("://") || name.Any(char.IsControl)) name = uri.Host;
        if (agent == null || agent.Any(c => c is < ' ' or > '~'))
            throw new InvalidDataException("订阅的 User-Agent 含有无效字符。");
        return new Feed(name, url, agent.Trim());
    }

    public static Task<byte[]> DownloadAsync(Feed feed, CancellationToken token = default)
        => DownloadAsync(feed, Client, token);

    internal static async Task<byte[]> DownloadAsync(Feed feed, HttpClient client, CancellationToken token)
    {
        feed = Create(feed.Name, feed.Url, feed.Agent);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(45));
        var url = new Uri(feed.Url);
        try
        {
            for (int redirects = 0; ; redirects++)
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, url);
                request.Headers.TryAddWithoutValidation("User-Agent", feed.Agent == "" ? "mihomo" : feed.Agent);
                using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead,
                    deadline.Token).ConfigureAwait(false);
                if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308)
                {
                    if (redirects >= 5 || response.Headers.Location is not Uri location
                        || !Uri.TryCreate(url, location, out url) || !Accepts(url))
                        throw new InvalidDataException("订阅服务器重定向异常，请检查链接。");
                    continue;
                }
                if (response.StatusCode != HttpStatusCode.OK)
                    throw new InvalidDataException($"订阅服务器返回 HTTP {(int)response.StatusCode}，请检查链接是否有效。");
                if (response.Content.Headers.ContentLength > Limit) throw TooLarge();
                using var stream = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
                using var data = new MemoryStream();
                byte[] buffer = new byte[32 * 1024];
                while (true)
                {
                    int count = await stream.ReadAsync(buffer, deadline.Token).ConfigureAwait(false);
                    if (count == 0) break;
                    if (data.Length + count > Limit) throw TooLarge();
                    data.Write(buffer, 0, count);
                }
                byte[] payload = data.ToArray();
                if (payload.FirstOrDefault(b => b > 32) is 0 or (byte)'<' || Array.IndexOf(payload, (byte)0) >= 0)
                    throw new InvalidDataException("订阅内容为空或格式错误，请检查订阅链接。");
                return payload;
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (InvalidDataException) { throw; }
        catch (Exception ex) when (ex is HttpRequestException or IOException or OperationCanceledException or FormatException)
        {
            // HTTP exceptions can contain the private subscription URL.
            throw new IOException("无法连接订阅服务器，请检查网络后重试。");
        }
    }

    static InvalidDataException TooLarge() => new("订阅文件超过 8 MB。");

    public static List<Feed> Import(string path)
    {
        const int readOnly = 1, row = 100, done = 101;
        const string sql = "SELECT Remarks, Url, UserAgent FROM SubItem WHERE Enabled = 1 ORDER BY Sort";
        static InvalidDataException CannotRead() => new("无法读取 v2rayN 的订阅数据库，请手动添加订阅。");
        nint db = 0, statement = 0;
        string Column(int index) => Marshal.PtrToStringUTF8(Sqlite.sqlite3_column_text(statement, index)) ?? "";
        try
        {
            if (Sqlite.sqlite3_open_v2(path, out db, readOnly, 0) != 0
                || Sqlite.sqlite3_busy_timeout(db, 500) != 0
                || Sqlite.sqlite3_prepare_v2(db, sql, -1, out statement, 0) != 0) throw CannotRead();
            var feeds = new List<Feed>();
            var seen = new HashSet<string>();
            int status;
            while ((status = Sqlite.sqlite3_step(statement)) == row)
            {
                try
                {
                    var feed = Create(Column(0), Column(1), Column(2));
                    if (seen.Add(feed.Url)) feeds.Add(feed);
                }
                catch (InvalidDataException) { /* Skip invalid records. */ }
            }
            if (status != done) throw CannotRead();
            if (feeds.Count == 0) throw new InvalidDataException("v2rayN 中没有可导入的已启用 HTTPS 订阅。");
            return feeds;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException) { throw CannotRead(); }
        finally
        {
            if (statement != 0) Sqlite.sqlite3_finalize(statement);
            if (db != 0) Sqlite.sqlite3_close(db);
        }
    }

    internal static class Sqlite
    {
        const string Library = "winsqlite3.dll";
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_open_v2([MarshalAs(UnmanagedType.LPUTF8Str)] string path,
            out nint db, int flags, nint vfs);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_busy_timeout(nint db, int ms);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_prepare_v2(nint db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql,
            int length, out nint statement, nint tail);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_step(nint statement);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern nint sqlite3_column_text(nint statement, int column);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_finalize(nint statement);
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32), DllImport(Library)]
        internal static extern int sqlite3_close(nint db);
    }
}
