import Foundation

public struct FlowError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public enum RoutingMode: String, Codable, CaseIterable, Sendable {
    case bypass = "绕过大陆"
    case global = "全局"
    case direct = "直连"
}

public struct Profile: Codable, Equatable, Sendable {
    public let sources: [Data]
    public let rules: [RoutingRule]
    public var selection: String?
    public let mode: RoutingMode

    public init(sources: [Data], rules: [RoutingRule], selection: String? = nil, mode: RoutingMode = .bypass) {
        self.sources = sources
        self.rules = rules
        self.selection = selection
        self.mode = mode
    }

    // Reusing a file provider name on reload makes Mihomo close all sessions
    // from that provider. The node names and selection remain stable.
    static func feedName(_ index: Int, version: UUID) -> String {
        "feed-\(index)-\(version)"
    }

    func config(socket: String, tun: Bool, version: UUID, rulesDirectory: URL) throws -> Data {
        guard !sources.isEmpty, sources.count <= 32,
              sources.allSatisfy({ !$0.isEmpty && $0.count <= 8 * 1024 * 1024 }),
              sources.reduce(0, { $0 + $1.count }) <= 20 * 1024 * 1024,
              rules.count <= 2000 else {
            throw FlowError("需要 1 至 32 个订阅，总大小不超过 20 MB，规则不超过 2000 条。")
        }
        let names = sources.indices.map { Self.feedName($0, version: version) }
        var providers = [String: Any]()
        for (i, name) in names.enumerated() {
            var provider: [String: Any] = [
                "type": "file", "path": "./\(version)/feed-\(i).txt",
                "health-check": ["enable": false], "interval": 0
            ]
            if i > 0 { provider["override"] = ["additional-prefix": "[\(i+1)] "] }
            providers[name] = provider
        }
        let dns: [String: Any] = [
            "enable": tun, "ipv6": true, "enhanced-mode": "fake-ip",
            "fake-ip-range": "198.18.0.1/16",
            "fake-ip-filter": ["+.local", "+.lan", "+.home.arpa", "localhost", "time.*.com"],
            "default-nameserver": ["223.5.5.5", "119.29.29.29"],
            "proxy-server-nameserver": ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"],
            "nameserver": ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"]
        ]
        let tunnel: [String: Any] = [
            "enable": tun, "stack": "mixed", "auto-route": true, "auto-detect-interface": true,
            "mtu": 1500, "dns-hijack": ["any:53", "tcp://any:53"]
        ]
        let config: [String: Any] = [
            "mode": "rule", "allow-lan": false, "ipv6": true, "log-level": "warning",
            "find-process-mode": "strict",
            "external-controller-unix": socket, "profile": ["store-selected": false],
            "proxy-providers": providers,
            "proxy-groups": [["name": "PROXY", "type": "select", "use": names]],
            "rule-providers": mode == .bypass ? Routing.providers(in: rulesDirectory) : [:],
            "rules": try Routing.rules(rules, mode: mode),
            "tun": tunnel, "dns": dns,
            "sniffer": ["enable": tun, "parse-pure-ip": true, "override-destination": false,
                        "sniff": ["TLS": ["ports": [443, 8443]],
                                  "HTTP": ["ports": [80, 8080]], "QUIC": ["ports": [443, 8443]]]]
        ]
        return try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

public struct Activity: Codable, Identifiable, Sendable {
    public let id: String
    public let host: String
    public let ip: String
    public let via: String
    public let rule: String
    public let timestamp: Date
    public var process: String? = nil
    public var app: String? = nil
    public var isDirect: Bool { via == "DIRECT" }
}

public struct Snapshot: Codable, Sendable {
    public var connected = false
    public var nodes = [String]()
    public var counts = [Int]()
    public var selection = ""
    public var delays = [String: Int]()
    public var upload: Int64 = 0
    public var download: Int64 = 0
    public var activity = [Activity]()
    /// Present only when applying a change to the running routing policy.
    public var closedConnections: Int?
    public var connectionWarning: String?
    private var recentFailures: [DialFailure]?
    public var failures: [DialFailure] {
        get { recentFailures ?? [] }
        set { recentFailures = newValue }
    }
    public var error: String?
    public init() {}
}

public enum Command: Codable, Sendable {
    case status, keepAlive, start(Profile), stop, select(String), test(String)
    public func call(path: String = Channel.path, uid: uid_t = 0) throws -> Snapshot {
        let data = try Channel.send(JSONEncoder().encode(self), path: path, serverUID: uid, timeout: 35)
        let result = try JSONDecoder().decode(Snapshot.self, from: data)
        if let error = result.error { throw FlowError(error) }
        return result
    }
}
