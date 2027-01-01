using System.Globalization;
using System.Net;
using System.Text.Json;

namespace Flow;

public sealed record Rule(string Value, string Decision);
public sealed record Page(string Name, string Mode, List<Rule> Rules);

public static class Profile
{
    static InvalidDataException InvalidTarget() => new("请输入有效的域名、网址、IP 地址或 CIDR 网段。");

    public static Rule Normalize(string input, string decision)
    {
        if (decision is not ("direct" or "proxy"))
            throw new InvalidDataException("请选择代理或直连。");
        if (string.IsNullOrWhiteSpace(input)) throw InvalidTarget();
        string target = input.Trim().ToLowerInvariant();
        if (target.Any(char.IsControl)) throw InvalidTarget();
        if (target.StartsWith("https://") || target.StartsWith("http://"))
        {
            if (!Uri.TryCreate(target, UriKind.Absolute, out var url) || url.UserInfo != "" || url.Host == "")
                throw InvalidTarget();
            target = url.Host;
        }
        if (target.StartsWith('[') && target.EndsWith(']') && target.Contains(':')) target = target[1..^1];
        if (target.EndsWith('.')) target = target[..^1];

        string[] parts = target.Split('/');
        string host = parts[0];
        if (host.Contains(':') || host.All(c => char.IsAsciiDigit(c) || c == '.'))
        {
            if (parts.Length > 2 || host.Any(c => !char.IsAsciiHexDigit(c) && c != ':' && c != '.')
                || !IPAddress.TryParse(host, out var address))
                throw InvalidTarget();
            byte[] bytes = address.GetAddressBytes();
            if (bytes.Length == 4 && address.ToString() != host) throw InvalidTarget();
            int width = bytes.Length * 8;
            int prefix = width;
            if (parts.Length == 2 && (!int.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out prefix)
                || prefix > width || prefix.ToString(CultureInfo.InvariantCulture) != parts[1])) throw InvalidTarget();
            for (int i = 0; i < bytes.Length; i++)
                bytes[i] &= (byte)(0xff << Math.Clamp((i + 1) * 8 - prefix, 0, 8));
            string network = new IPAddress(bytes).ToString();
            return new Rule(prefix == width ? network : $"{network}/{prefix}", decision);
        }

        if (parts.Length != 1) throw InvalidTarget();
        string domain;
        try { domain = new IdnMapping { UseStd3AsciiRules = true }.GetAscii(target).ToLowerInvariant(); }
        catch (ArgumentException) { throw InvalidTarget(); }
        if (domain.Length > 253 || (!domain.Contains('.') && domain != "localhost") || IPAddress.TryParse(domain, out _)
            || domain.Split('.').Any(label => label.Length is < 1 or > 63 || label.StartsWith('-') || label.EndsWith('-')
                || !label.All(c => char.IsAsciiLetterOrDigit(c) || c == '-'))) throw InvalidTarget();
        return new Rule(domain, decision);
    }

    static (int Priority, string Text) Expression(Rule rule)
    {
        string dest = rule.Decision == "proxy" ? "PROXY" : "DIRECT";
        string[] parts = rule.Value.Split('/');
        if (!IPAddress.TryParse(parts[0], out var address))
            return (129 + rule.Value.Length, $"DOMAIN-SUFFIX,{rule.Value},{dest}");
        bool v6 = address.GetAddressBytes().Length == 16;
        int prefix = parts.Length == 2 ? int.Parse(parts[1], CultureInfo.InvariantCulture) : v6 ? 128 : 32;
        string kind = v6 ? "IP-CIDR6" : "IP-CIDR";
        return (prefix, $"{kind},{parts[0]}/{prefix},{dest},no-resolve");
    }

    internal static string[] Rules(Page page)
    {
        if (page.Rules.Count > 2000) throw new InvalidDataException("每个方案最多可设置 2000 条规则。");
        var normalized = page.Rules.Select(r => Normalize(r.Value, r.Decision)).ToList();
        if (normalized.Select(r => r.Value).Distinct().Count() != normalized.Count)
            throw new InvalidDataException("同一地址只能设置一条分流规则。");

        string[] defaults = page.Mode switch
        {
            "全局" => ["MATCH,PROXY"],
            "直连" => ["MATCH,DIRECT"],
            "绕过大陆" => [
                "RULE-SET,private-domain,DIRECT",
                "DOMAIN-SUFFIX,cn,DIRECT",
                "RULE-SET,cn-domain,DIRECT",
                "RULE-SET,private-ip,DIRECT,no-resolve",
                "RULE-SET,cn-ip,DIRECT",
                "MATCH,PROXY"
            ],
            _ => throw new InvalidDataException("无法识别分流模式。")
        };
        return normalized.Select(Expression).OrderByDescending(e => e.Priority)
            .Select(e => e.Text).Concat(defaults).ToArray();
    }

    internal static readonly string[] LocalRules = ["private-domain", "private-ip", "cn-domain", "cn-ip"];

    internal static string RulePath(string rulesDirectory, string name) =>
        Path.Combine(rulesDirectory, name + ".mrs");

    internal static string SafePaths(string rulesDirectory)
    {
        // Mihomo uses the host's path-list separator (';' on Windows, ':' on macOS).
        if (!Path.IsPathFullyQualified(rulesDirectory) || rulesDirectory.Contains(Path.PathSeparator))
            throw new InvalidDataException("规则目录路径无效，请检查 Flow 安装目录。");
        return string.Join(Path.PathSeparator, LocalRules.Select(name => RulePath(rulesDirectory, name)));
    }

    // Mihomo closes existing sessions on initialization of a file provider
    // with the same name. Only internal provider IDs change, never node names.
    internal static string FeedName(int index, Guid? generation) =>
        generation == null ? $"feed-{index}" : $"feed-{index}-{generation:N}";

    public static string Build(int count, Page page, bool tun, string controller, string secret, string rulesDirectory,
        Guid? generation = null)
    {
        if (count is < 1 or > 32) throw new InvalidDataException("需要 1 至 32 个订阅。");
        if (!IPEndPoint.TryParse(controller, out var endpoint) || !endpoint.Address.Equals(IPAddress.Loopback)
            || endpoint.Port == 0 || endpoint.ToString() != controller || string.IsNullOrWhiteSpace(secret))
            throw new InvalidDataException("请使用本机管理端口和非空密钥。");

        var providers = new Dictionary<string, object>();
        for (int i = 0; i < count; i++)
        {
            var provider = new Dictionary<string, object>
            {
                ["type"] = "file", ["path"] = generation == null ? $"./feed-{i}.txt" : $"./{generation:N}/feed-{i}.txt",
                ["health-check"] = new { enable = false }, ["interval"] = 0
            };
            if (i > 0) provider["override"] = new Dictionary<string, string> { ["additional-prefix"] = $"[{i + 1}] " };
            providers.Add(FeedName(i, generation), provider);
        }
        string[] resolvers = ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"];
        var config = new Dictionary<string, object>
        {
            ["mode"] = "rule", ["allow-lan"] = false, ["ipv6"] = true, ["log-level"] = "warning",
            ["find-process-mode"] = "strict", ["external-controller"] = controller, ["secret"] = secret,
            ["profile"] = new Dictionary<string, bool> { ["store-selected"] = false },
            ["proxy-providers"] = providers,
            ["proxy-groups"] = new[] { new { name = "PROXY", type = "select", use = providers.Keys } },
            ["rule-providers"] = (page.Mode == "绕过大陆" ? LocalRules : []).ToDictionary(name => name, name => new
            {
                type = "file", format = "mrs", path = RulePath(rulesDirectory, name),
                behavior = name.EndsWith("-ip", StringComparison.Ordinal) ? "ipcidr" : "domain"
            }),
            ["rules"] = Rules(page),
            ["tun"] = new Dictionary<string, object>
            {
                ["enable"] = tun, ["stack"] = "mixed", ["auto-route"] = true,
                ["auto-detect-interface"] = true, ["mtu"] = 1500, ["dns-hijack"] = new[] { "any:53", "tcp://any:53" }
            },
            ["dns"] = new Dictionary<string, object>
            {
                ["enable"] = tun, ["ipv6"] = true, ["enhanced-mode"] = "fake-ip", ["fake-ip-range"] = "198.18.0.1/16",
                ["fake-ip-filter"] = new[] { "+.local", "+.lan", "+.home.arpa", "localhost", "time.*.com" },
                ["default-nameserver"] = new[] { "223.5.5.5", "119.29.29.29" },
                ["proxy-server-nameserver"] = resolvers, ["nameserver"] = resolvers
            },
            ["sniffer"] = new Dictionary<string, object>
            {
                ["enable"] = tun, ["parse-pure-ip"] = true, ["override-destination"] = false,
                ["sniff"] = new
                {
                    TLS = new { ports = new[] { 443, 8443 } }, HTTP = new { ports = new[] { 80, 8080 } },
                    QUIC = new { ports = new[] { 443, 8443 } }
                }
            }
        };
        return JsonSerializer.Serialize(config);
    }
}
