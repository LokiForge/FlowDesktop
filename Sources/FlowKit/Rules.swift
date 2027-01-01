import Foundation
import Network

public enum Decision: String, Codable, CaseIterable, Sendable {
    case proxy, direct
}

private enum RuleError: LocalizedError {
    case invalid, duplicate

    var errorDescription: String? {
        switch self {
        case .invalid: return "请输入有效的域名、网址、IP 地址或 CIDR 网段。"
        case .duplicate: return "同一地址只能设置一条分流规则。"
        }
    }
}

public struct RoutingRule: Codable, Equatable, Identifiable, Sendable {
    public let value: String
    public let decision: Decision
    public var id: String { value }
    let prefix: Int?

    private enum CodingKeys: CodingKey { case value, decision }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(String.self, forKey: .value),
                      decision: fields.decode(Decision.self, forKey: .decision))
    }

    public init(_ input: String, decision: Decision) throws {
        self.decision = decision
        var target = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, target.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RuleError.invalid
        }
        if target.hasPrefix("https://") || target.hasPrefix("http://") {
            guard let url = URL(string: target), url.user == nil, url.password == nil,
                  let host = url.host, !host.isEmpty else { throw RuleError.invalid }
            target = host
        }
        if target.hasPrefix("["), target.hasSuffix("]"), target.contains(":") {
            target = String(target.dropFirst().dropLast())
        }
        if target.hasSuffix(".") { target.removeLast() }

        let parts = target.split(separator: "/", omittingEmptySubsequences: false)
        let host = String(parts[0])
        if host.contains(":") || host.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) {
            guard !host.contains("%"), parts.count <= 2 else { throw RuleError.invalid }
            var bytes: Data
            if let ip = IPv4Address(host), ip.debugDescription == host {
                bytes = ip.rawValue
            } else if let ip = IPv6Address(host) {
                bytes = ip.rawValue
            } else {
                throw RuleError.invalid
            }
            let width = bytes.count * 8
            let bits = parts.count == 2 ? Int(parts[1]) : width
            guard let bits, (0...width).contains(bits),
                  parts.count == 1 || parts[1] == String(bits) else { throw RuleError.invalid }
            prefix = bits
            // Keep one identity per network, even if the input included host bits.
            for index in bytes.indices {
                bytes[index] &= UInt8.max << max(0, 8 * (index + 1) - bits)
            }
            let address = IPv4Address(bytes)?.debugDescription ?? IPv6Address(bytes)?.debugDescription
            guard let address else { throw RuleError.invalid }
            value = bits == width ? address : "\(address)/\(bits)"
        } else {
            guard parts.count == 1,
                  target.unicodeScalars.allSatisfy({ !$0.isASCII || Self.domainCharacters.contains($0) }),
                  let domain = URL(string: "https://" + target)?.host?.lowercased(),
                  !domain.isEmpty, domain.utf8.count <= 253,
                  domain.unicodeScalars.allSatisfy(Self.domainCharacters.contains),
                  domain.contains(".") || domain == "localhost" else { throw RuleError.invalid }
            for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
                guard (1...63).contains(label.utf8.count), !label.hasPrefix("-"), !label.hasSuffix("-")
                    else { throw RuleError.invalid }
            }
            value = domain
            prefix = nil
        }
    }

    private static let domainCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")

    // Longer suffixes and narrower CIDRs take precedence. Domain overrides win over IP overrides.
    fileprivate var priority: Int { prefix ?? (129 + value.utf8.count) }

    fileprivate var expression: String {
        let destination = decision == .proxy ? "PROXY" : "DIRECT"
        guard let prefix else { return "DOMAIN-SUFFIX,\(value),\(destination)" }
        let kind = value.contains(":") ? "IP-CIDR6" : "IP-CIDR"
        let network = value.contains("/") ? value : "\(value)/\(prefix)"
        return "\(kind),\(network),\(destination),no-resolve"
    }
}

public enum Routing {
    static let providerNames = ["private-domain", "private-ip", "cn-domain", "cn-ip"]

    static func providerFiles(in directory: URL) -> [String: URL] {
        Dictionary(uniqueKeysWithValues: providerNames.map { ($0, directory.appending(path: "\($0).mrs")) })
    }

    public static func providers(in directory: URL) -> [String: [String: String]] {
        Dictionary(uniqueKeysWithValues: providerFiles(in: directory).map { name, file in
            (name, ["type": "file", "format": "mrs", "path": file.path,
                    "behavior": name.hasSuffix("-ip") ? "ipcidr" : "domain"])
        })
    }

    public static func rules(_ custom: [RoutingRule], mode: RoutingMode = .bypass) throws -> [String] {
        guard Set(custom.map(\.value)).count == custom.count else { throw RuleError.duplicate }
        let overrides = custom.sorted { $0.priority > $1.priority }.map(\.expression)
        // Use PROXY instead of Mihomo's independent GLOBAL group to keep the selected node.
        switch mode {
        case .global: return overrides + ["MATCH,PROXY"]
        case .direct: return overrides + ["MATCH,DIRECT"]
        case .bypass:
            return overrides + [
                "RULE-SET,private-domain,DIRECT",
                "DOMAIN-SUFFIX,cn,DIRECT",
                "RULE-SET,cn-domain,DIRECT",
                "RULE-SET,private-ip,DIRECT,no-resolve",
                "RULE-SET,cn-ip,DIRECT",
                "MATCH,PROXY"
            ]
        }
    }
}
