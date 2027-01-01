using System.Globalization;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Flow;

internal static class Links
{
    static InvalidDataException Invalid() => new("请输入有效的 HTTP 或 HTTPS 地址，不要包含用户名或密码。");

    public static string Normalize(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || Encoding.UTF8.GetByteCount(raw) > 2048 || raw.Any(char.IsControl))
            throw Invalid();
        string address = raw.Trim();
        if (address.Any(char.IsWhiteSpace) || address.Contains('\\')) throw Invalid();
        int fragment = address.IndexOf('#');
        if (fragment >= 0) address = address[..fragment];
        if (Regex.IsMatch(address, "%(?![0-9a-fA-F]{2})|%(00|0[aAdD])")) throw Invalid();

        bool http = address.StartsWith("http://", StringComparison.OrdinalIgnoreCase);
        bool https = address.StartsWith("https://", StringComparison.OrdinalIgnoreCase);
        string scheme = http ? "http://" : "https://";
        string rest = http || https ? address[scheme.Length..] : address;
        int cut = rest.IndexOfAny(['/', '?']);
        string authority = cut < 0 ? rest : rest[..cut];
        if (authority.Length == 0 || authority.Contains('@') || authority.Contains('%')
            || !Uri.TryCreate(scheme + rest, UriKind.Absolute, out var uri)
            || uri.Host.Length == 0 || uri.UserInfo.Length > 0)
            throw Invalid();

        // Inspect the original authority before Uri can shorten an IPv4 address or drop an empty port.
        int colon = authority.EndsWith(']') ? -1 : authority.LastIndexOf(':');
        string host = colon < 0 ? authority : authority[..colon];
        string port = colon < 0 ? "" : authority[colon..];
        if (colon >= 0)
        {
            if (!ushort.TryParse(port.AsSpan(1), NumberStyles.None, CultureInfo.InvariantCulture, out var number)
                || number == 0 || uri.Port != number) throw Invalid();
            if (!http && !https && host.ToLowerInvariant() is "http" or "https" or "javascript" or "file"
                or "data" or "ftp" or "mailto") throw Invalid();
        }
        if (host.StartsWith('[') && host.EndsWith(']'))
        {
            if (uri.HostNameType != UriHostNameType.IPv6 || !IPAddress.TryParse(host[1..^1], out var ip))
                throw Invalid();
            host = $"[{ip}]";
        }
        else if (host.All(c => char.IsAsciiDigit(c) || c == '.'))
        {
            if (!IPAddress.TryParse(host, out var ip) || ip.ToString() != host) throw Invalid();
        }
        else
        {
            try { host = new IdnMapping { UseStd3AsciiRules = true }.GetAscii(host).ToLowerInvariant(); }
            catch (ArgumentException) { throw Invalid(); }
            string domain = host.EndsWith('.') ? host[..^1] : host;
            if (domain.Length > 253 || IPAddress.TryParse(domain, out _) || domain.Split('.').Any(label =>
                label.Length is < 1 or > 63 || label.StartsWith('-') || label.EndsWith('-') ||
                !label.All(c => char.IsAsciiLetterOrDigit(c) || c == '-'))) throw Invalid();
        }
        // Uri.PathAndQuery would rewrite existing escapes such as %41 in a signed query.
        var result = new StringBuilder(scheme).Append(host).Append(port);
        if (cut >= 0)
        {
            foreach (byte b in Encoding.UTF8.GetBytes(rest[cut..]))
            {
                char c = (char)b;
                if (char.IsAsciiLetterOrDigit(c) || "-._~!$&'()*+,;=:@/?%".Contains(c)) result.Append(c);
                else result.Append('%').Append(b.ToString("X2", CultureInfo.InvariantCulture));
            }
        }
        if (result.Length > 2048) throw Invalid();
        return result.ToString();
    }

    // The first Windows build stored only the selected URL. Keep that custom selection on upgrade.
    public static List<string> All(Library state)
    {
        var items = state.TestUrls.Distinct().ToList();
        if (!items.Contains(state.TestUrl)) items.Add(state.TestUrl);
        return items;
    }

    public static Library Edit(Library state, string action, string value, string input)
    {
        var items = All(state);
        string selected = state.TestUrl;
        int index = items.IndexOf(value);
        if (index < 0 && !(action == "linkSave" && string.IsNullOrEmpty(value)))
            throw new InvalidDataException("找不到该测试链接。");

        switch (action)
        {
            case "linkChoose":
                selected = value;
                break;
            case "linkSave":
                string url = Normalize(input);
                if (url == value) return state;
                if (items.Contains(url)) throw new InvalidDataException("已存在相同的测试链接。");
                if (index < 0) items.Add(url);
                else items[index] = url;
                if (index < 0 || selected == value) selected = url;
                break;
            case "linkRemove":
                if (items.Count == 1) return state;
                items.RemoveAt(index);
                if (selected == value) selected = items[0];
                break;
            default:
                throw new InvalidDataException("未知的测试链接操作。");
        }
        return state with { TestUrl = selected, TestUrls = items };
    }
}

internal static class RuleEdits
{
    public static Library Edit(Library state, string action, string page, string value, string decision)
    {
        var pages = state.Pages.ToList();
        int index = pages.FindIndex(p => p.Name == page);
        if (index < 0) throw new InvalidDataException("找不到该规则页。");
        var source = pages[index];
        bool builtin = page is "绕过大陆" or "全局" or "直连";
        string active = state.ActivePage;
        switch (action)
        {
            case "activatePage":
                active = page;
                break;
            case "copyPage":
            case "renamePage":
                bool copy = action == "copyPage";
                if (!copy && builtin) throw new InvalidDataException("无法重命名内置方案。");
                string name = value.Trim();
                if (name.Length == 0 || name.Any(char.IsControl))
                    throw new InvalidDataException("请输入有效的规则页名称。");
                if (pages.Any(p => (copy || p.Name != page) &&
                    string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase)))
                    throw new InvalidDataException("已有同名规则页。");
                if (copy) pages.Add(source with { Name = name, Rules = [.. source.Rules] });
                else
                {
                    pages[index] = source with { Name = name };
                    if (active == page) active = name;
                }
                break;
            case "removePage":
                if (builtin) throw new InvalidDataException("无法删除内置方案。");
                if (active == page) throw new InvalidDataException("请先切换到其他规则页。");
                pages.RemoveAt(index);
                break;
            case "saveRule":
            case "removeRule":
                if (page is "全局" or "直连") throw new InvalidDataException("内置方案只读，请编辑副本。");
                bool save = action == "saveRule";
                var rule = Profile.Normalize(value, save ? decision : "proxy");
                if (save && source.Rules.Contains(rule)) return state;
                var rules = source.Rules.Where(r => r.Value != rule.Value).ToList();
                if (save) rules.Insert(0, rule);
                if (rules.Count > 2000) throw new InvalidDataException("每个方案最多可设置 2000 条规则。");
                pages[index] = source with { Rules = rules };
                break;
            default:
                throw new InvalidDataException("未知的规则操作。");
        }
        return state with { Pages = pages, ActivePage = active };
    }
}
