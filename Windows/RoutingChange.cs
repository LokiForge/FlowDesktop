using System.Net;
using System.Text.Json;

namespace Flow;

// The controller has already classified the connection. Only reconsider sockets
// whose winning override or fallback changed, preserving more specific exceptions.
internal sealed class RoutingChange
{
    enum Route { Direct, Proxy, RuleSets }

    sealed class Policy
    {
        readonly Dictionary<string, Route> domains = new(StringComparer.OrdinalIgnoreCase);
        readonly List<(IPNetwork Network, Route Route)> networks = [];
        readonly Route fallback;

        public Policy(Page page)
        {
            fallback = page.Mode switch
            {
                "直连" => Route.Direct, "全局" => Route.Proxy, "绕过大陆" => Route.RuleSets,
                _ => throw new InvalidDataException("无法识别分流模式。")
            };
            foreach (var raw in page.Rules)
            {
                var rule = Profile.Normalize(raw.Value, raw.Decision);
                var route = rule.Decision == "direct" ? Route.Direct : Route.Proxy;
                if (rule.Value.Contains('/')) networks.Add((IPNetwork.Parse(rule.Value), route));
                else if (IPAddress.TryParse(rule.Value, out var ip))
                    networks.Add((new IPNetwork(ip, ip.GetAddressBytes().Length * 8), route));
                else domains.Add(rule.Value, route);
            }
            networks.Sort((a, b) => b.Network.PrefixLength.CompareTo(a.Network.PrefixLength));
        }

        public Route Match(string host, IPAddress? ip)
        {
            // Domain suffixes precede all IP overrides. Match complete labels only.
            while (host.Length > 0)
            {
                if (domains.TryGetValue(host, out var route)) return route;
                int dot = host.IndexOf('.');
                if (dot < 0) break;
                host = host[(dot + 1)..];
            }
            if (ip != null)
                foreach (var pair in networks)
                    if (pair.Network.Contains(ip)) return pair.Route;
            return fallback;
        }
    }

    readonly Policy oldPolicy, newPolicy;

    RoutingChange(Page previous, Page next)
    {
        oldPolicy = new(previous);
        newPolicy = new(next);
    }

    public static RoutingChange? Between(Page previous, Page next) =>
        previous.Mode == next.Mode && previous.Rules.SequenceEqual(next.Rules) ? null : new(previous, next);

    static string Text(JsonElement meta, string name) =>
        meta.TryGetProperty(name, out var field) && field.ValueKind == JsonValueKind.String ? field.GetString()! : "";

    public bool NeedsReconnect(JsonElement row, DateTimeOffset reloadStarted)
    {
        if (row.ValueKind != JsonValueKind.Object ||
            !row.TryGetProperty("metadata", out var meta) || meta.ValueKind != JsonValueKind.Object ||
            !row.TryGetProperty("chains", out var chains) || chains.ValueKind != JsonValueKind.Array ||
            chains.GetArrayLength() == 0 || chains[0].ValueKind != JsonValueKind.String) return false;
        string host = Text(meta, "sniffHost");
        if (host.Length == 0) host = Text(meta, "host");
        host = host.TrimEnd('.');
        IPAddress.TryParse(Text(meta, "destinationIP"), out var ip);
        Route before = oldPolicy.Match(host, ip), after = newPolicy.Match(host, ip);
        if (before == after) return false;

        // Only the kernel knows the result of its mainland/private rule sets.
        // When falling back to them, leave newly classified connections alone.
        if (after == Route.RuleSets)
            return !row.TryGetProperty("start", out var stamp) || stamp.ValueKind != JsonValueKind.String ||
                !stamp.TryGetDateTimeOffset(out var start) || start < reloadStarted;
        return chains[0].ValueEquals("DIRECT") != (after == Route.Direct);
    }
}
