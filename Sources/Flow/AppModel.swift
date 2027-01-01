import AppKit
import CFNetwork
import FlowKit
import FlowControl
import ServiceManagement
import SwiftUI

enum Page: String, CaseIterable {
    case home = "节点", feeds = "订阅", rules = "规则", logs = "日志", probe = "测试链接"
}

@MainActor
final class AppModel: ObservableObject {
    @Published var page = Page.home
    @Published private(set) var saved = Library() {
        didSet { if loaded && !importing { exportSettings() } }
    }
    @Published private(set) var connected = false {
        didSet { if oldValue != connected { shareStatus() } }
    }
    private let files = SharedFiles()
    private var importing = false
    @Published private(set) var busy = false
    @Published private(set) var systemProxy = false
    @Published private(set) var upload: Int64 = 0
    @Published private(set) var download: Int64 = 0
    @Published private(set) var delays = [String: Int]()
    @Published private(set) var events = [Event]()
    @Published private(set) var failures = [DialFailure]()
    private let eventLog = EventLog()
    private let failureLog = FailureArchive()
    @Published private(set) var installed = Installer.installed
    @Published private(set) var message = "就绪"
    @Published private(set) var failed = false
    @Published var confirmInstall = false
    @Published var confirmUninstall = false
    private var offeredInstallation = false
    private var retry = Date.distantPast
    private var refresh = Date.distantPast
    private var last: (Date, Snapshot)?
    private var loaded = false
    private var generation = 0
    private var activity: NSObjectProtocol?
    private var lastHeartbeat = Date.distantPast
    private static let assets = Bundle.main.resourceURL!.appendingPathComponent("Service")

    init() {
        do {
            saved = try Library.read()
            loaded = true
            checkProxy()
        } catch { report(FlowError("本地数据无法读取，已暂停写入。")) }
    }

    func start() {
        failures = failureLog.records
        record("Flow 已启动")
        if loaded { exportSettings() }
        Task {
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func checkProxy() {
        let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        let keys = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
        let active = keys.contains { settings[$0] as? Bool == true }
        if systemProxy != active { systemProxy = active }
    }

    private func tick() async {
        checkProxy()
        if !busy && loaded { await importSettings() }
        if connected && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                             reason: "监测本机 TUN 连接")
        } else if !connected, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if busy && connected && Date().timeIntervalSince(lastHeartbeat) > 20 {
            lastHeartbeat = Date()
            _ = await Task.detached { try? Command.keepAlive.call() }.value
            return
        }
        if loaded && !busy && !installed && !offeredInstallation && !saved.nodes.isEmpty {
            offeredInstallation = true
            confirmInstall = true
        }
        if !busy && installed && loaded && !saved.nodes.isEmpty {
            let stamp = generation
            let snapshot = await Task.detached { try? Command.status.call() }.value
            guard !busy && stamp == generation else { return }
            if let snapshot, snapshot.connected {
                if !connected { record("TUN 已连接") }
                let fresh = failureLog.ingest(identifyApplications(snapshot.failures))
                if !fresh.isEmpty {
                    failures = failureLog.records
                    eventLog.recordBatch(fresh.reversed().map { recent in
                        "直连失败 \(recent.host):\(recent.port) · \(recent.sourceDescription) · \(recent.reason) · \(recent.rule)"
                    }, level: "error")
                }
                if eventLog.ingestConnections(snapshot.activity) || !fresh.isEmpty {
                    events = eventLog.recent(limit: 1000, filter: nil)
                }
                lastHeartbeat = Date()
                connected = true
                if let (date, previous) = last {
                    let elapsed = max(Date().timeIntervalSince(date), 0.1)
                    upload = Int64(Double(max(0, snapshot.upload - previous.upload)) / elapsed)
                    download = Int64(Double(max(0, snapshot.download - previous.download)) / elapsed)
                }
                last = (Date(), snapshot)
            } else {
                if connected { resetTraffic(); record("TUN 连接中断", level: "error") }
                if Date() >= retry { connect() }
            }
        }
        if !busy, saved.hours > 0, Date() > refresh {
            let due = saved.dueFeeds()
            if !due.isEmpty {
                refresh = Date().addingTimeInterval(900)
                sync(due)
            }
        }
    }

    private func identifyApplications(_ batch: [DialFailure]) -> [DialFailure] {
        guard !batch.isEmpty else { return [] }
        let known = Set(failures.map(\.id))
        let fresh = batch.filter { !known.contains($0.id) }
        guard fresh.contains(where: { $0.process != nil }) else { return fresh }
        let names = Set(fresh.compactMap(\.process))
        var applications = [String: Set<String>]()
        for running in NSWorkspace.shared.runningApplications {
            guard let executable = running.executableURL, names.contains(executable.lastPathComponent),
                  let bundle = executable.pathComponents.first(where: { $0.hasSuffix(".app") }),
                  bundle.count > 4, bundle.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            applications[executable.lastPathComponent, default: []].insert(String(bundle.dropLast(4)))
        }
        return fresh.map { event in
            guard let process = event.process, let owners = applications[process], owners.count == 1 else {
                return event
            }
            var result = event
            result.app = owners.first
            result.process = nil
            return result
        }
    }

    private func resetTraffic() {
        connected = false
        last = nil
        upload = 0
        download = 0
    }

    func report(_ error: Error) {
        message = error.localizedDescription
        failed = true
        record(message, level: "error")
    }

    private func record(_ text: String, level: String = "info") {
        eventLog.record(text, level: level)
        events = eventLog.recent(limit: 1000, filter: nil)
    }

    private func run(_ title: String, _ operation: @escaping @MainActor () async throws -> String) {
        guard loaded, !busy else { return }
        generation += 1
        busy = true
        failed = false
        message = title
        Task {
            defer { busy = false }
            do { message = try await operation(); record(message) }
            catch { report(error) }
        }
    }

    @discardableResult
    private func commit(_ pending: Library, routingOnly: Bool = false) async throws -> Snapshot? {
        if routingOnly && connected && pending.selection != nil {
            // The running engine validates and rolls back the update. The existing
            // subscription and node list need no second, throwaway engine.
            return try await apply(pending)
        }
        let assets = Self.assets, previous = saved
        let next = try await Task.detached { try pending.validated(resources: assets, previous: previous) }.value
        return try await apply(next)
    }

    @discardableResult
    private func apply(_ next: Library) async throws -> Snapshot? {
        // An edit may arrive before the first status poll after reopening Flow.
        if !connected && installed && !saved.nodes.isEmpty {
            connected = await Task.detached { (try? Command.status.call().connected) == true }.value
        }
        let wasConnected = connected
        var state: Snapshot?
        if wasConnected {
            let command: Command = next.nodes.isEmpty ? .stop : .start(next.profile)
            state = try await Task.detached { try command.call() }.value
        }
        do {
            if let state, !next.nodes.isEmpty && (!state.connected || state.selection != next.selection) {
                throw FlowError("未确认内核状态，配置未保存。")
            }
            try next.save()
        } catch {
            let prior = saved.profile
            if wasConnected { _ = await Task.detached { try? Command.start(prior).call() }.value }
            throw error
        }
        if next.nodes.isEmpty { resetTraffic() }
        if saved.nodes != next.nodes || saved.entries.map(\.updated) != next.entries.map(\.updated) { delays = [:] }
        saved = next
        return state
    }

    private func sync(_ feeds: [Feed]) {
        run("正在刷新订阅…") { [self] in
            let result = try await saved.refreshing(feeds, resources: Self.assets)
            try await apply(result.library)
            if result.failures > 0 {
                throw FlowError("已刷新 \(feeds.count - result.failures) 个订阅，\(result.failures) 个失败，失败项保持不变")
            }
            return "订阅已刷新，共 \(saved.nodes.count) 个节点"
        }
    }
    private func changeFeeds(_ edit: (inout Library) throws -> String) throws {
        guard loaded, !busy else { throw FlowError("请稍后重试。") }
        var next = saved
        let confirmation = try edit(&next)
        try next.save()
        saved = next
        failed = false
        message = confirmation
        record(message)
    }
    func addFeeds(_ feeds: [Feed]) throws {
        try changeFeeds { library in
            let count = try library.addFeeds(feeds)
            return "已保存 \(count) 个订阅，请手动刷新获取节点"
        }
    }
    func editFeed(_ id: UUID, name: String, link: String, agent: String) throws {
        try changeFeeds { library in
            let entry = try library.editFeed(id, name: name, link: link, agent: agent)
            return entry.needsManualRefresh ? "订阅已保存，请手动刷新获取节点" : "订阅已保存"
        }
    }
    func importV2RayN() {
        do { try addFeeds(FeedLoader.fromV2RayN()) }
        catch { report(error) }
    }
    func update(_ id: UUID? = nil) {
        let feeds = saved.entries.filter { id == nil || $0.id == id }.map(\.feed)
        sync(feeds)
    }
    func remove(_ id: UUID) {
        run("正在移除…") { [self] in
            var next = saved
            guard let index = next.entries.firstIndex(where: { $0.id == id }) else {
                throw FlowError("找不到此订阅。")
            }
            let removed = next.entries.remove(at: index)
            if removed.pending {
                try next.save()
                saved = next
            } else {
                try await commit(next)
            }
            return "订阅已移除"
        }
    }
    func addNode(_ node: ManualNode, completion: @escaping () -> Void) {
        run("正在添加节点…") { [self] in
            var next = saved
            try next.addNode(node)
            try await commit(next)
            completion()
            return "节点已添加"
        }
    }
    func removeNode(_ id: UUID) {
        run("正在移除节点…") { [self] in
            var next = saved
            next.removeNode(id)
            try await commit(next)
            return "节点已移除"
        }
    }
    func interval(_ hours: Int) {
        guard loaded && !busy else { return }
        var next = saved
        next.hours = hours
        do { try next.save(); saved = next; refresh = .distantPast } catch { report(error) }
    }
    private func savePages<T>(_ edit: (inout Library) throws -> T) throws -> T {
        guard loaded, !busy else { throw FlowError("请稍后重试。") }
        var next = saved
        let result = try edit(&next)
        try next.save()
        saved = next
        failed = false
        message = "规则页已保存"
        record(message)
        return result
    }

    func duplicatePage(_ id: String, name: String) throws -> String {
        try savePages { try $0.duplicatePage(id, name: name) }
    }

    func renamePage(_ id: String, name: String) throws {
        try savePages { try $0.renamePage(id, name: name) }
    }

    func deletePage(_ id: String) throws {
        try savePages { try $0.deletePage(id) }
    }

    func activatePage(_ id: String) {
        guard saved.activePage.id != id else { return }
        run("正在切换规则…") { [self] in
            var next = saved
            try next.activatePage(id)
            let state = try await commit(next, routingOnly: true)
            return routingMessage("已启用「\(saved.activePage.name)」", state)
        }
    }

    private func routingMessage(_ text: String, _ state: Snapshot?) -> String {
        guard let state else { return "已保存，连接时生效" }
        if let warning = state.connectionWarning {
            failed = true
            return "规则已生效 · \(warning)"
        }
        if let count = state.closedConnections, count > 0 {
            return "\(text) · 已关闭 \(count) 条旧连接"
        }
        return text
    }

    func setRule(_ rule: RoutingRule, pageID: String, remove: Bool = false) {
        let action = rule.decision == .proxy ? "代理" : "直连"
        let title = remove ? "正在移除规则…" : "正在设为\(action)…"
        run(title) { [self] in
            guard let page = saved.rulePages.first(where: { $0.id == pageID }) else {
                throw FlowError("找不到该规则页。")
            }
            var rules = page.rules.filter { $0.id != rule.id }
            if !remove { rules.insert(rule, at: 0) }
            var next = saved
            try next.editPage(pageID, rules: rules)
            if pageID != saved.activePage.id {
                try next.save()
                saved = next
                return "规则已保存，启用此方案后生效"
            }
            let state = try await commit(next, routingOnly: true)
            let text = remove ? "已移除 \(rule.value) 的规则" : "\(rule.value) 已设为\(action)"
            return routingMessage(text, state)
        }
    }
    func select(_ name: String) {
        guard saved.selection != name else { return }
        run("正在切换…") { [self] in
            try await switchNode(name)
            return "节点已选择"
        }
    }
    func test() {
        run("正在测试延迟…") { [self] in
            try await measure()
            return "\(delays.values.filter { $0 > 0 }.count) / \(delays.count) 个节点测试通过"
        }
    }
    func clearLogs() {
        generation += 1
        defer {
            events = eventLog.recent(limit: 1000, filter: nil)
            failures = failureLog.records
        }
        do {
            try failureLog.clear()
            try eventLog.clear()
            failed = false
            message = "日志已清空"
        } catch {
            failed = true
            message = "部分日志未能清空，请检查文件权限。"
        }
    }

    func changeLinks(_ edit: (inout TestLinks) throws -> Void) throws {
        guard loaded, !busy else { throw FlowError("请稍后重试。") }
        var next = saved
        try edit(&next.testLinks)
        try next.save()
        if next.testLinks.selected != saved.testLinks.selected { delays.removeAll() }
        saved = next
        failed = false
        message = "测试链接已保存"
    }

    var tunnelStatus: String {
        if connected { return "TUN 已连接" }
        if saved.nodes.isEmpty { return saved.entries.isEmpty ? "等待添加节点" : "等待刷新订阅" }
        if !installed { return "TUN 待授权" }
        return failed ? "TUN 等待重试" : "TUN 连接中"
    }

    func connect(install: Bool = false) {
        guard !saved.nodes.isEmpty else { return }
        retry = Date().addingTimeInterval(15)
        run(install ? "正在安装后台服务…" : "正在连接 TUN…") { [self] in
            if install {
                try await Task.detached { try Installer.install() }.value
                installed = Installer.installed
                for _ in 0..<50 {
                    if FileManager.default.fileExists(atPath: Channel.path) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            let profile = saved.profile
            let snapshot = try await Task.detached { try Command.start(profile).call() }.value
            connected = snapshot.connected
            guard connected else { throw FlowError("TUN 尚未就绪，正在重试。") }
            return "TUN 已自动连接"
        }
    }

    var login: Bool { SMAppService.mainApp.status == .enabled }
    func setLogin(_ enabled: Bool) {
        run("正在设置登录项…") { [self] in
            let app = SMAppService.mainApp
            if enabled {
                if app.status != .requiresApproval { try app.register() }
                if app.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else { try await app.unregister() }
            var next = saved
            next.connectAtLogin = enabled
            try next.save()
            saved = next
            return enabled && !login ? "请在系统设置中允许登录项" : "登录设置已更新"
        }
    }

    func uninstall() {
        run("正在卸载后台服务…") { [self] in
            try await Task.detached { try Installer.uninstall() }.value
            offeredInstallation = true
            resetTraffic()
            installed = Installer.installed
            if login { try await SMAppService.mainApp.unregister() }
            saved.connectAtLogin = false
            try saved.save()
            return "后台服务已卸载"
        }
    }

    func shutdown() {
        record("Flow 退出")
        if installed { _ = try? Command.stop.call() }
        try? files.status(saved, connected: false, running: false)
    }
}

extension AppModel {
    private func switchNode(_ name: String) async throws {
        guard saved.nodes.contains(name) else { throw FlowError("节点不存在。") }
        var next = saved
        next.selection = name
        let previous = saved.selection
        if connected {
            let state = try await Task.detached { try Command.select(name).call() }.value
            guard state.connected, state.selection == name else { throw FlowError("未确认节点切换。") }
        }
        do { try next.save() }
        catch {
            if connected, let previous { _ = await Task.detached { try? Command.select(previous).call() }.value }
            throw error
        }
        saved = next
    }

    private func measure() async throws {
        let profile = saved.profile, live = connected, assets = Self.assets
        let target = saved.testLinks.selected
        let result = try await Task.detached {
            if live { return try Command.test(target).call().delays }
            let engine = try Engine(resources: assets, tun: false)
            defer { engine.stop() }
            _ = try engine.apply(profile)
            return try engine.test(target)
        }.value
        delays = Dictionary(uniqueKeysWithValues: saved.nodes.map { ($0, result[$0] ?? 0) })
        exportSettings()
    }

    private func exportSettings() {
        do {
            try files.publish(saved, delays: delays)
            try files.status(saved, connected: connected)
        } catch { report(error) }
    }

    private func shareStatus() {
        if loaded { try? files.status(saved, connected: connected) }
    }

    private func importSettings() async {
        do {
            guard let edit = try files.pending(for: saved) else { return }
            importing = true
            generation += 1
            busy = true
            defer { busy = false; importing = false }
            let apply = edit.library.profile != saved.profile
            let state: Snapshot?
            if apply {
                state = try await commit(edit.library, routingOnly: true)
            } else {
                state = nil
                try edit.library.save()
                saved = edit.library
            }
            files.accept(edit)
            exportSettings()
            failed = false
            message = apply ? routingMessage("文件配置已生效", state) : "文件配置已保存"
            record(message)
        } catch {
            files.reject(error)
            shareStatus()
            report(error)
        }
    }
}
