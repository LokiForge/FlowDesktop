import Foundation
import LocalHTTP

struct SourceEndpoint: Hashable {
    let ip: String
    let port: UInt16
    let udp: Bool
}

// Called on the existing serialized status poll, outside the packet forwarding path.
final class SourceCache {
    struct Owner {
        let process: String?
        let app: String?
        var pid: Int32? = nil
        static let unknown = Owner(process: nil, app: nil)
    }
    private struct Sample {
        let time: Date
        let sockets: [flow_tcp_owner]
        let owners: [Int32: Owner]
    }
    private var history = [Sample]()
    private let localIP: String
    private var active: [String: Owner] = [:]
    private var failed: [UUID: Owner] = [:]
    private let lookup: ((Set<SourceEndpoint>) -> [SourceEndpoint: Owner])?

    init(localIP: String = "198.18.0.1", lookup: ((Set<SourceEndpoint>) -> [SourceEndpoint: Owner])? = nil) {
        self.localIP = localIP
        self.lookup = lookup
    }

    // A dial can time out before it ever appears in /connections. Keep only
    // short-lived, in-memory evidence from TCP scans we already needed.
    func remember(_ sockets: [flow_tcp_owner], owners: [Int32: Owner], at time: Date) {
        if history.count == 8 { history.removeFirst() }
        history.append(Sample(time: time, sockets: sockets, owners: owners))
    }

    private func previousOwner(_ failure: DialFailure, currentScan: Bool = false) -> Owner? {
        guard let key = failure.endpoint, !key.udp, key.ip == localIP,
              !history.isEmpty else { return nil }
        var ip = in_addr()
        let literal = inet_pton(AF_INET, failure.host, &ip) == 1
        var found: Owner?
        var destination: UInt32?
        for sample in history.reversed() {
            let age = failure.timestamp.timeIntervalSince(sample.time)
            guard (currentScan ? -2...0 : 0...6).contains(age) else { continue }
            for socket in sample.sockets where socket.local_port == key.port {
                // Only accept a domain in place of an address for Flow's fake IP pool.
                let matches = literal ? socket.destination == ip.s_addr :
                    UInt32(bigEndian: socket.destination) >> 16 == 0xc612
                guard matches, socket.remote_port == failure.port,
                      destination == nil || destination == socket.destination,
                      found == nil || found?.pid == socket.pid else { return .unknown }
                destination = socket.destination
                if found == nil || (found?.process == nil && found?.app == nil) {
                    found = sample.owners[socket.pid] ?? Owner(process: nil, app: nil, pid: socket.pid)
                }
            }
        }
        return found
    }

    func enrich(_ state: inout Snapshot, endpoints: [String: SourceEndpoint]) {
        if !history.isEmpty { history.removeAll { $0.time.timeIntervalSinceNow < -8 } }
        var pending = Set<SourceEndpoint>()
        for item in state.activity where item.app == nil && item.process == nil && active[item.id] == nil {
            if let key = endpoints[item.id] { pending.insert(key) }
        }
        var failures = state.failures
        for item in failures where item.app == nil && item.process == nil && failed[item.id] == nil {
            if let owner = previousOwner(item) {
                failed[item.id] = owner
            } else if let key = item.endpoint, abs(item.timestamp.timeIntervalSinceNow) < 2 {
                pending.insert(key)
            }
        }
        let resolved = pending.isEmpty ? [:] : (lookup?(pending) ?? scan(pending))
        var live = [String: Owner]()
        for idx in state.activity.indices {
            let entry = state.activity[idx]
            guard entry.app == nil && entry.process == nil else { continue }
            let owner = active[entry.id] ?? endpoints[entry.id].flatMap { resolved[$0] } ?? .unknown
            live[entry.id] = owner
            state.activity[idx].app = owner.app
            state.activity[idx].process = owner.process
        }
        active = live
        var known = [UUID: Owner]()
        for idx in failures.indices {
            let entry = failures[idx]
            guard entry.app == nil && entry.process == nil else { continue }
            let owner: Owner
            if let cached = failed[entry.id] {
                owner = cached
            } else if let key = entry.endpoint, abs(entry.timestamp.timeIntervalSinceNow) < 2,
                      let candidate = resolved[key] {
                if !key.udp && key.ip == localIP && lookup == nil {
                    let current = previousOwner(entry, currentScan: true)
                    owner = current?.pid == candidate.pid ? candidate : .unknown
                } else {
                    owner = candidate
                }
            } else {
                owner = .unknown
            }
            known[entry.id] = owner
            failures[idx].app = owner.app
            failures[idx].process = owner.process
            failures[idx].pid = owner.pid
        }
        failed = known
        state.failures = failures
    }

    private func scan(_ keys: Set<SourceEndpoint>) -> [SourceEndpoint: Owner] {
        let ordered = Array(keys)
        var requests = ordered.map { key in
            var entry = flow_endpoint()
            entry.port = key.port
            entry.udp = key.udp ? 1 : 0
            let bytes = Array(key.ip.utf8) + [UInt8(0)]
            withUnsafeMutableBytes(of: &entry.address) { buf in
                if bytes.count <= buf.count { buf.copyBytes(from: bytes) }
            }
            return entry
        }
        let count = requests.count
        var used = 0
        let sockets = [flow_tcp_owner](unsafeUninitializedCapacity: 1024) { buffer, initialized in
            _ = flow_lookup_with_tcp(&requests, count, inet_addr(localIP), buffer.baseAddress, buffer.count, &used)
            initialized = used
        }
        let time = Date()
        var identities = [Int32: Owner]()
        func identify(_ pid: Int32) -> Owner {
            if let known = identities[pid] { return known }
            var path = [CChar](repeating: 0, count: 4096)
            let length = flow_pid_path(pid, &path, 4096)
            let name = ProcessIdentity.source(["processPath": length > 0 ? String(cString: path) : ""])
            let owner = Owner(process: name.process, app: name.app, pid: pid)
            identities[pid] = owner
            return owner
        }
        var result = [SourceEndpoint: Owner]()
        for (key, entry) in zip(ordered, requests) where entry.pid > 0 {
            result[key] = identify(entry.pid)
        }
        if !sockets.isEmpty {
            var owners = [Int32: Owner]()
            for socket in sockets where owners[socket.pid] == nil {
                if owners.count == 64 { break }
                owners[socket.pid] = identities[socket.pid] ?? history.last?.owners[socket.pid] ?? identify(socket.pid)
            }
            remember(sockets, owners: owners, at: time)
        }
        return result
    }
}
