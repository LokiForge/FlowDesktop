import Foundation
import Network

/// Only the kernel knows the result of a mainland/private rule-set lookup.
/// nil below means the connection must be classified by those sets again.
private struct RoutePolicy {
    let mode: RoutingMode
    private var domains = [Substring: Decision]()
    private var networks = [(bytes: Data, bits: Int, decision: Decision)]()

    init(_ profile: Profile) {
        mode = profile.mode
        for rule in profile.rules {
            if let bits = rule.prefix {
                let ip = String(rule.value.prefix { $0 != "/" })
                if let bytes = Self.address(ip) { networks.append((bytes, bits, rule.decision)) }
            } else {
                domains[rule.value[...]] = rule.decision
            }
        }
        networks.sort { $0.bits > $1.bits }
    }

    private static func address(_ ip: String) -> Data? {
        IPv4Address(ip)?.rawValue ?? IPv6Address(ip)?.rawValue
    }

    func decision(host: String, ip: String) -> Decision? {
        var suffix = host.lowercased()[...]
        if suffix.last == "." { suffix.removeLast() }
        while !suffix.isEmpty {
            if let match = domains[suffix] { return match }
            guard let dot = suffix.firstIndex(of: ".") else { break }
            suffix = suffix[suffix.index(after: dot)...]
        }
        if !networks.isEmpty, !ip.isEmpty, let address = Self.address(ip) {
            for net in networks where address.count == net.bytes.count {
                let n = net.bits / 8
                guard address.prefix(n) == net.bytes.prefix(n) else { continue }
                let rest = net.bits % 8
                if rest == 0 || (address[n] & (UInt8.max << (8 - rest))) == net.bytes[n] {
                    return net.decision
                }
            }
        }
        switch mode {
        case .direct: return .direct
        case .global: return .proxy
        case .bypass: return nil
        }
    }
}

struct RoutingChange {
    private let old: RoutePolicy
    private let new: RoutePolicy

    init?(from: Profile, to: Profile) {
        guard from.mode != to.mode || from.rules != to.rules else { return nil }
        old = RoutePolicy(from)
        new = RoutePolicy(to)
    }

    func needsReconnect(_ row: [String: Any], before reload: Date) -> Bool {
        guard let meta = row["metadata"] as? [String: Any],
              let via = (row["chains"] as? [String])?.first else { return false }
        let sniffed = meta["sniffHost"] as? String ?? ""
        let host = sniffed.isEmpty ? meta["host"] as? String ?? "" : sniffed
        let ip = meta["destinationIP"] as? String ?? ""
        let before = old.decision(host: host, ip: ip)
        let after = new.decision(host: host, ip: ip)
        guard before != after else { return false }
        // An override was removed or the default switched back to rule sets.
        // Avoid invalidating new connections already routed by those sets.
        guard let after else {
            if let stamp = row["start"] as? String,
               let started = try? Date.ISO8601FormatStyle(includingFractionalSeconds: stamp.contains(".")).parse(stamp) {
                return started < reload
            }
            return true
        }
        return (via == "DIRECT") != (after == .direct)
    }
}
