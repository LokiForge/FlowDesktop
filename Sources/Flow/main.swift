import Foundation
import CFNetwork
import FlowKit
import ServiceManagement

// The UI sends one request at a time over private inherited pipes.
typealias Object = [String: Any]
let resources = Bundle.main.executableURL!.deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "Resources/Service")
// Keep the Flow 1.4 data file across the product rename.
let saved = Library.folder.appending(path: "Flow-v2.json")
let systemProxy = SystemProxy()
var connected = false
let invalid = FlowError("无法处理本地请求。")
func object<T: Encodable>(_ value: T) throws -> Any {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try JSONSerialization.jsonObject(with: encoder.encode(value))
}
func load() throws -> Any {
    if FileManager.default.fileExists(atPath: saved.path) {
        return try JSONSerialization.jsonObject(with: Data(contentsOf: saved))
    }
    let library = try Library.read()
    let entries = try library.entries.map { entry -> Object in
        let fields = try object(entry) as? Object
        return ["name": entry.feed.name, "url": entry.feed.link, "agent": entry.feed.agent,
                "count": entry.count, "updated": Int(entry.updated?.timeIntervalSince1970 ?? 0),
                "data": fields?["data"] as? String ?? "", "changed": entry.needsManualRefresh]
    }
    return ["entries": entries, "manualNodes": try object(library.manualNodes),
            "pages": try object(library.rulePages), "activePage": library.activePage.name,
            "selection": library.selection ?? "", "nodes": library.nodes, "hours": library.hours,
            "testUrls": library.testLinks.items, "testUrl": library.testLinks.selected] as Object
}
func plan(_ value: Any?) throws -> Profile {
    guard let data = value as? Object, let page = data["page"] as? Object,
          let sources = data["sources"], let mode = page["mode"], let rules = page["rules"] else { throw invalid }
    let fields: Object = ["sources": sources, "mode": mode, "rules": rules, "selection": data["selection"] ?? ""]
    return try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: fields))
}
func handle(_ input: Object) throws -> Any {
    let data = input["data"]
    switch input["method"] as? String {
    case "proxy-on":
        guard let port = data as? Int else { throw invalid }
        try systemProxy.start(port)
    case "proxy-off": try systemProxy.restore()
    case "proxy-check": return systemProxy.active(data as? Int ?? 0)
    case "system":
        let proxy = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? Object ?? [:]
        let active = ["HTTPEnable","HTTPSEnable","SOCKSEnable","ProxyAutoConfigEnable","ProxyAutoDiscoveryEnable"]
            .contains { (proxy[$0] as? NSNumber)?.boolValue == true }
        return ["installed": Installer.present, "current": Installer.installed,
                "login": SMAppService.mainApp.status == .enabled, "proxy": active]
    case "login":
        if data as? Bool == true { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    case "install":
        if data as? Bool == true {
            try Installer.install()
            for _ in 0..<80 {
                if (try? Command.status.call()) != nil { return true }
                usleep(100_000)
            }
            throw FlowError("服务启动超时，请稍后重试。")
        } else { try Installer.uninstall() }
    case "load": return try load()
    case "save":
        guard let data = data as? Object else { throw invalid }
        try FileManager.default.createDirectory(at: Library.folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: data).write(to: saved, options: .atomic)
    case "start":
        let result = try Command.start(plan(data)).call()
        guard result.connected else { throw FlowError("TUN 未连接。") }
        connected = true
        return try object(result)
    case "stop":
        if connected { _ = try Command.stop.call(); connected = false }
    case "select":
        guard let name = data as? String else { throw invalid }
        _ = try Command.select(name).call()
    case "sample":
        let result = try Command.status.call()
        guard result.connected else { throw FlowError("TUN 连接中断。") }
        var resultData = try object(result) as! Object
        resultData["failures"] = try object(result.failures)
        return resultData
    case "test":
        guard let args = data as? Object, let url = args["url"] as? String else { throw invalid }
        guard connected else { throw FlowError("TUN 未连接。") }
        return try Command.test(url).call().delays
    default: throw invalid
    }
    return true
}

if CommandLine.arguments.dropFirst().first == "--identity" { print(Bundle.main.bundleIdentifier ?? "unbundled", resources.lastPathComponent); exit(0) }
guard CommandLine.arguments.dropFirst().first == "--bridge", getuid() != 0 else { exit(1) }
umask(0o077)
while let line = readLine() {
    autoreleasepool {
        var response: Object
        do {
            guard let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object else { throw invalid }
            response = ["data": try handle(request)]
        } catch {
            response = ["error": (error as? LocalizedError)?.errorDescription ?? "Mac 本地操作失败，请检查文件或服务权限。"]
        }
        guard var bytes = try? JSONSerialization.data(withJSONObject: response) else { exit(1) }
        bytes.append(10)
        FileHandle.standardOutput.write(bytes)
    }
}
if connected { _ = try? Command.stop.call() }
systemProxy.close()
