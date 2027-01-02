import Foundation
import LocalHTTP

/// All methods on a running instance are serialized by the owning service.
public final class Engine {
    private let executable: URL
    private let directory: URL
    private let rulesDirectory: URL
    private let tun: Bool
    private let process = Process()
    private let failures = DialFailureLog()
    private let sources = SourceCache()
    private var current: Profile?
    private var generation = UUID()
    var configFile: URL { directory.appending(path: generation.uuidString).appending(path: "config.json") }
    private var socket: String { directory.appendingPathComponent("api.sock").path }
    public var running: Bool { process.isRunning }
    private let fm = FileManager.default
    private var cleanedUp = false

    public init(resources: URL, tun: Bool, binary: URL? = nil) throws {
        self.executable = binary ?? resources.appendingPathComponent("mihomo")
        self.tun = tun
        rulesDirectory = resources.appending(path: "rules").resolvingSymlinksInPath()
        // Mihomo splits SAFE_PATHS on ':' on macOS.
        guard !rulesDirectory.path.contains(":") else { throw FlowError("规则目录路径不能包含冒号。") }
        var template = Array("/private/tmp/flow.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw FlowError("无法创建内核运行目录。") }
        directory = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    }

    deinit { stop() }

    public func stop() {
        guard !cleanedUp else { return }
        if running {
            process.terminate()
            for _ in 0..<80 where running { usleep(25_000) }
            if running { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        do {
            try fm.removeItem(at: directory)
            cleanedUp = true
        } catch {
            cleanedUp = !fm.fileExists(atPath: directory.path)
        }
    }

    func query(_ path: String, body: [String: String]? = nil, timeout: Int32 = 1800) throws -> [String: Any] {
        let url = "http://localhost" + path
        let response: local_reply
        if let body {
            let data = try JSONEncoder().encode(body)
            response = local_http(socket, url, String(decoding: data, as: UTF8.self), timeout)
        } else {
            response = local_http(socket, url, nil, timeout)
        }
        defer { free(response.bytes) }
        if response.status == 504 && path.hasPrefix("/group/PROXY/delay?") { return [:] }
        guard (200...299).contains(response.status) else { throw FlowError("内核接口无响应，请重新连接。") }
        guard let bytes = response.bytes, response.size > 0 else { return [:] }
        let data = Data(bytes: bytes, count: response.size)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func stage(_ profile: Profile, id: UUID) throws -> URL {
        if profile.mode == .bypass {
            for file in Routing.providerFiles(in: rulesDirectory).values {
                guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true, (info.fileSize ?? 0) > 0 else {
                    throw FlowError("分流文件 \(file.lastPathComponent) 缺失或不可用，请重新安装 VeyKite。")
                }
            }
        }
        let config = try profile.config(socket: socket, tun: tun, version: id, rulesDirectory: rulesDirectory)
        let folder = directory.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var completed = false
        defer { if !completed { try? fm.removeItem(at: folder) } }
        for (i, source) in profile.sources.enumerated() {
            try source.write(to: folder.appendingPathComponent("feed-\(i).txt"), options: .atomic)
        }
        let file = folder.appendingPathComponent("config.json")
        try config.write(to: file, options: .atomic)
        completed = true
        return file
    }

    private func launch(_ file: URL) throws {
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.arguments = ["-d", directory.path, "-f", file.path]
        // Grant only the four bundled files outside the private runtime directory.
        let paths = Routing.providerFiles(in: rulesDirectory).values.map(\.path).joined(separator: ":")
        process.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SAFE_PATHS": paths]
        let output = Pipe()
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [failures] stream in
            let data = stream.availableData
            if data.isEmpty {
                stream.readabilityHandler = nil
            } else {
                failures.consume(data)
            }
        }
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        for _ in 0..<100 {
            guard running else { break }
            if (try? query("/version")) != nil { return }
            usleep(50_000)
        }
        throw FlowError("内核启动失败，请检查订阅数据与分流文件。")
    }

    public func apply(_ profile: Profile) throws -> Snapshot {
        let id = UUID()
        let file = try stage(profile, id: id)
        let previous = configFile.deletingLastPathComponent()
        let change = current.flatMap { RoutingChange(from: $0, to: profile) }
        let reloadStarted = Date()
        do {
            if running {
                _ = try query("/configs?force=true", body: ["path": file.path], timeout: 8000)
            } else {
                try launch(file)
            }
            var result = try verify(profile, version: id)
            if let change {
                closeStaleConnections(change, before: reloadStarted, result: &result)
            }
            try? fm.removeItem(at: previous)
            current = profile
            current?.selection = result.selection
            generation = id
            return result
        } catch {
            try? fm.removeItem(at: file.deletingLastPathComponent())
            if let current, running {
                do {
                    // tmp_cleaner can remove a long-running generation. Recreate
                    // it from the last accepted profile before rolling back.
                    let restored = UUID()
                    let config = try stage(current, id: restored)
                    _ = try query("/configs?force=true", body: ["path": config.path], timeout: 8000)
                    _ = try verify(current, version: restored)
                    generation = restored
                    try? fm.removeItem(at: previous)
                } catch {
                    stop()
                    throw FlowError("新配置未通过验证，恢复原配置失败，已停止内核。请检查规则文件并重新连接。")
                }
            } else {
                stop()
            }
            throw error
        }
    }

    // On cold start /version can respond before the file providers have loaded.
    // A completed reload can return 204 even for a broken provider. Fail that
    // check immediately so the previous policy can be restored.
    static func verifyRuleProviders(starting: Bool, read: (Int32) throws -> [String: Any]) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var missing = Routing.providerNames
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let timeout = Int32(min(1800, ceil(remaining * 1000)))
            let providers = try read(timeout)["providers"] as? [String: [String: Any]]
            missing = Routing.providerNames.filter { name in
                (providers?[name]?["ruleCount"] as? Int ?? 0) <= 0
            }
            if missing.isEmpty { return }
            guard starting else { break }
            let delay = min(0.05, deadline - ProcessInfo.processInfo.systemUptime)
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        }
        let reason = starting ? "加载超时" : "未加载"
        throw FlowError("规则集 \(missing.joined(separator: "、")) \(reason)，无法启用「绕过大陆」。")
    }

    private func verify(_ profile: Profile, version: UUID) throws -> Snapshot {
        if profile.mode == .bypass {
            try Self.verifyRuleProviders(starting: current == nil) { timeout in
                try query("/providers/rules", timeout: timeout)
            }
        }
        let expected = try Routing.rules(profile.rules, mode: profile.mode)
        guard let actual = try query("/rules")["rules"] as? [[String: Any]],
              actual.count == expected.count, zip(expected, actual).allSatisfy(Self.matchesRule)
        else { throw FlowError("内核分流规则与方案不一致，未应用本次更改。") }

        var result = try inspect(count: profile.sources.count, version: version)
        if let preferred = profile.selection, result.nodes.contains(preferred), preferred != result.selection {
            _ = try query("/proxies/PROXY", body: ["name": preferred])
            guard try query("/proxies/PROXY")["now"] as? String == preferred else {
                throw FlowError("内核未切换到指定节点。")
            }
            result.selection = preferred
        }
        if tun {
            for _ in 0..<40 {
                if hasTunnel() { result.connected = true; break }
                usleep(50_000)
            }
            guard result.connected else { throw FlowError("TUN 网卡未就绪，请检查权限与其他 VPN。") }
        }
        return result
    }

    private static func matchesRule(_ expression: String, _ row: [String: Any]) -> Bool {
        let parts = expression.components(separatedBy: ",")
        let type: String
        switch parts.first {
        case "MATCH": type = "Match"
        case "DOMAIN-SUFFIX": type = "DomainSuffix"
        case "IP-CIDR", "IP-CIDR6": type = "IPCIDR"
        case "RULE-SET": type = "RuleSet"
        default: return false
        }
        return row["type"] as? String == type &&
            row["payload"] as? String == (type == "Match" ? "" : parts[1]) &&
            row["proxy"] as? String == parts[type == "Match" ? 1 : 2] &&
            (row["extra"] as? [String: Any])?["disabled"] as? Bool != true
    }

    private func closeStaleConnections(_ change: RoutingChange, before: Date, result: inout Snapshot) {
        // Query the full table after verification. The UI's 500-row sample can
        // omit pooled browser sockets and is up to a second old.
        guard let list = try? query("/connections")["connections"],
              list is NSNull || list is [[String: Any]] else {
            result.connectionWarning = "无法检查旧连接，请重新打开受影响的页面"
            return
        }
        // Mihomo encodes a nil slice as null when the table is empty.
        let rows = list as? [[String: Any]] ?? []
        var closed = 0
        let deadline = DispatchTime.now() + .seconds(3)
        for row in rows where change.needsReconnect(row, before: before) {
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
                  DispatchTime.now() < deadline else {
                result.connectionWarning = "部分旧连接未关闭，请重新打开受影响的页面"
                continue
            }
            let status = local_close_connection(socket, id, 500)
            if (200...299).contains(status) { closed += 1 }
            else if status != 404 { result.connectionWarning = "部分旧连接未关闭，请重新打开受影响的页面" }
        }
        result.closedConnections = closed
    }

    private func inspect(count: Int, version: UUID) throws -> Snapshot {
        let group = try query("/proxies/PROXY")
        let providers = try query("/providers/proxies")["providers"] as? [String: Any] ?? [:]
        var result = Snapshot()
        for i in 0..<count {
            let provider = providers[Profile.feedName(i, version: version)] as? [String: Any]
            let nodes = provider?["proxies"] as? [[String: Any]] ?? []
            guard !nodes.isEmpty else { throw FlowError("第 \(i+1) 个订阅没有可用节点，已保留原配置。") }
            result.counts.append(nodes.count)
        }
        result.nodes = group["all"] as? [String] ?? []
        result.selection = group["now"] as? String ?? ""
        guard !result.nodes.isEmpty, result.nodes.contains(result.selection),
              result.nodes.count == Set(result.nodes).count,
              Set(result.nodes).isDisjoint(with: ["DIRECT", "REJECT", "PASS", "GLOBAL", "PROXY"]) else {
            throw FlowError("节点名为空、重复或与内置策略冲突，请检查订阅。")
        }
        return result
    }

    public func select(_ name: String) throws {
        _ = try query("/proxies/PROXY", body: ["name": name])
        current?.selection = name
    }

    static func delayPath(_ raw: String) throws -> String {
        let url = try LinkProbe.parse(raw)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let target = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw FlowError("无法解析网址。")
        }
        return "/group/PROXY/delay?url=\(target)&timeout=4500"
    }

    public func test(_ target: String) throws -> [String: Int] {
        let result = try query(Self.delayPath(target), timeout: 25_000)
        return result.compactMapValues { $0 as? Int }
    }

    public func status() throws -> Snapshot {
        guard running else { return Snapshot() }
        var result = Snapshot()
        result.connected = tun && hasTunnel()
        result.selection = current?.selection ?? ""
        let data = try query("/connections")
        result.failures = failures.snapshot()
        result.upload = data["uploadTotal"] as? Int64 ?? 0
        result.download = data["downloadTotal"] as? Int64 ?? 0
        let items = data["connections"] as? [[String: Any]] ?? []
        var endpoints = [String: SourceEndpoint]()
        result.activity = items.prefix(500).compactMap { row in
            guard let id = row["id"] as? String, let meta = row["metadata"] as? [String: Any],
                  let via = (row["chains"] as? [String])?.first else { return nil }
            let host = meta["host"] as? String ?? ""
            let ip = meta["destinationIP"] as? String ?? ""
            let match = [row["rule"], row["rulePayload"]].compactMap { $0 as? String }.joined(separator: " ")
            let source = ProcessIdentity.source(meta)
            if let address = meta["sourceIP"] as? String, let rawPort = meta["sourcePort"],
               let port = UInt16(String(describing: rawPort)), let network = meta["network"] as? String {
                endpoints[id] = SourceEndpoint(ip: address, port: port, udp: network.lowercased() == "udp")
            }
            return Activity(id: id, host: host, ip: ip, via: via, rule: match, timestamp: Date(),
                            process: source.process, app: source.app)
        }
        sources.enrich(&result, endpoints: endpoints)
        return result
    }

    private func hasTunnel() -> Bool {
        guard let config = try? query("/configs")["tun"] as? [String: Any],
              config["enable"] as? Bool == true else { return false }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        var cursor = first
        while let value = cursor?.pointee {
            defer { cursor = value.ifa_next }
            guard let addr = value.ifa_addr, addr.pointee.sa_family == AF_INET,
                  String(cString: value.ifa_name).hasPrefix("utun") else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if ip == inet_addr("198.18.0.1") { return true }
        }
        return false
    }
}
