import Foundation
import SystemConfiguration
import Security
import FlowKit

// Only change the web proxies on the current network location. Keep exclusions,
// credentials and other service settings out of the recovery file.
final class SystemProxy {
    private typealias Fields = [String: Any]
    private let backup = Library.folder.appending(path: "web-proxy-recovery.plist")
    private var auth: AuthorizationRef?
    private var owned = false
    private let denied = FlowError("无法更改系统代理，请允许修改网络设置。")
    private let restoreFailed = FlowError("恢复系统代理失败，请在系统设置中核对网络代理，再点「关闭」。")

    deinit {
        if let auth { AuthorizationFree(auth, []) }
    }
    private func preferences() throws -> SCPreferences {
        if auth == nil {
            guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess else { throw denied }
        }
        guard let prefs = SCPreferencesCreateWithAuthorization(nil, "VeyKite" as CFString, nil, auth),
              SCPreferencesLock(prefs, false) else { throw denied }
        return prefs
    }
    private func settings(_ port: Int) -> Fields {
        ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
         "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port,
         "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
    }
    private func services(_ prefs: SCPreferences) throws -> [SCNetworkService] {
        guard let set = SCNetworkSetCopyCurrent(prefs),
              let list = SCNetworkSetCopyServices(set) as? [SCNetworkService] else { throw denied }
        return list.filter { service in
            guard SCNetworkServiceGetEnabled(service), let iface = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(iface) else { return false }
            return type == kSCNetworkInterfaceTypeEthernet || type == kSCNetworkInterfaceTypeIEEE80211
        }
    }

    func start(_ port: Int) throws {
        guard (1024...65535).contains(port) else { throw denied }
        try restore()
        let prefs = try preferences()
        defer { SCPreferencesUnlock(prefs) }
        var originals = [String: Fields]()
        let desired = settings(port)
        for service in try services(prefs) {
            guard let key = SCNetworkServiceGetServiceID(service),
                  let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  SCNetworkProtocolGetEnabled(proto) else { continue }
            let old = SCNetworkProtocolGetConfiguration(proto) as? Fields ?? [:]
            originals[key as String] = old.filter { desired.keys.contains($0.key) }
            let next = old.merging(desired) { _, new in new }
            guard SCNetworkProtocolSetConfiguration(proto, next as CFDictionary) else { throw denied }
        }
        guard !originals.isEmpty else { throw FlowError("未找到可设置系统代理的 Wi-Fi 或以太网服务。") }
        let snapshot: Fields = ["port": port, "originals": originals]
        let bytes = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0)
        try bytes.write(to: backup, options: .atomic)
        owned = true
        guard SCPreferencesCommitChanges(prefs), SCPreferencesApplyChanges(prefs) else { throw denied }
    }

    func active(_ port: Int) -> Bool {
        guard let prefs = SCPreferencesCreate(nil, "VeyKite" as CFString, nil),
              let all = try? services(prefs) else { return false }
        return all.contains { service in
            guard let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  let cfg = SCNetworkProtocolGetConfiguration(proto) as? Fields else { return false }
            return Self.pointsHere(cfg, "HTTP", port) && Self.pointsHere(cfg, "HTTPS", port)
        }
    }

    static func pointsHere(_ cfg: [String: Any], _ kind: String, _ port: Int) -> Bool {
        cfg[kind + "Proxy"] as? String == "127.0.0.1" &&
        cfg[kind + "Port"] as? Int == port && cfg[kind + "Enable"] as? Int == 1
    }
    // If another app edited a protocol while we were active, leave its values alone.
    static func restored(_ current: [String: Any], old: [String: Any], port: Int) -> [String: Any] {
        var result = current
        var ours = false
        for kind in ["HTTP", "HTTPS"] where current[kind + "Proxy"] as? String == "127.0.0.1"
            && current[kind + "Port"] as? Int == port {
            ours = true
            for suffix in ["Proxy", "Port", "Enable"] {
                let key = kind + suffix
                if suffix != "Enable" || current[key] as? Int == 1 { result[key] = old[key] }
            }
        }
        if ours {
            for key in ["SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
                where current[key] as? Int == 0 { result[key] = old[key] }
        }
        return result
    }
    func restore() throws {
        guard FileManager.default.fileExists(atPath: backup.path) else { owned = false; return }
        guard let bytes = try? Data(contentsOf: backup),
              let record = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? Fields,
              let port = record["port"] as? Int,
              let originals = record["originals"] as? [String: Fields] else { throw restoreFailed }
        let prefs = try preferences()
        defer { SCPreferencesUnlock(prefs) }
        var changed = false
        for (key, old) in originals {
            guard let service = SCNetworkServiceCopy(prefs, key as CFString),
                  let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  let current = SCNetworkProtocolGetConfiguration(proto) as? Fields else { continue }
            let next = Self.restored(current, old: old, port: port)
            if NSDictionary(dictionary: current).isEqual(to: next) { continue }
            guard SCNetworkProtocolSetConfiguration(proto, next as CFDictionary) else { throw restoreFailed }
            changed = true
        }
        if changed && (!SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs)) { throw restoreFailed }
        try FileManager.default.removeItem(at: backup)
        owned = false
    }

    func close() { if owned { try? restore() } }
}
