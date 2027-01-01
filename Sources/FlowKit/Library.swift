import Foundation

public struct Entry: Codable, Identifiable, Sendable {
    public var id: UUID { feed.id }
    public fileprivate(set) var feed: Feed
    public let updated: Date?
    public var count = 0
    let data: Data?
    public var pending: Bool { data == nil }
    // The previous cache still backs the live profile until a manual refresh
    // succeeds. Older libraries have no sourceChanged flag.
    fileprivate var sourceChanged: Bool?
    public var needsManualRefresh: Bool { pending || sourceChanged == true }
    public init(feed: Feed, data: Data? = nil) {
        self.feed = feed
        self.data = data
        updated = data == nil ? nil : Date()
    }
}

public struct RulePage: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var name: String
    public let mode: RoutingMode
    public var rules: [RoutingRule]
    public var isBuiltin: Bool { RoutingMode(rawValue: id) != nil }
}

public struct Library: Codable, Sendable {
    public var entries = [Entry]()
    private var localNodes: [ManualNode]?
    public var manualNodes: [ManualNode] { localNodes ?? [] }
    public var rules = [RoutingRule]()
    public var hours = 0
    public var selection: String?
    public var nodes = [String]()
    public var connectAtLogin = false
    private var routingMode: RoutingMode?
    private var copies: [RulePage]?
    private var activeCopyID: String?
    public var mode: RoutingMode {
        get { activePage.mode }
        set {
            activeCopyID = nil
            routingMode = newValue
        }
    }
    public var rulePages: [RulePage] {
        RoutingMode.allCases.map(builtin) + (copies ?? [])
    }
    public var activePage: RulePage {
        copies?.first { $0.id == activeCopyID } ?? builtin(routingMode ?? .bypass)
    }
    private func builtin(_ mode: RoutingMode) -> RulePage {
        RulePage(id: mode.rawValue, name: mode.rawValue, mode: mode, rules: mode == .bypass ? rules : [])
    }
    private func page(_ id: String) throws -> RulePage {
        guard let page = rulePages.first(where: { $0.id == id }) else {
            throw FlowError("找不到该规则页。")
        }
        return page
    }
    private func copyIndex(_ id: String) throws -> Int {
        guard let index = copies?.firstIndex(where: { $0.id == id }) else {
            throw FlowError("请选择一份规则副本。")
        }
        return index
    }
    private func checkedName(_ input: String, excluding id: String? = nil) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw FlowError("请输入有效的规则页名称。")
        }
        guard !rulePages.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame })
        else { throw FlowError("已有同名规则页。") }
        return name
    }
    public mutating func activatePage(_ id: String) throws {
        let selected = try page(id)
        routingMode = selected.mode
        activeCopyID = selected.isBuiltin ? nil : id
    }
    @discardableResult
    public mutating func duplicatePage(_ id: String, name: String) throws -> String {
        let source = try page(id)
        let copy = RulePage(id: UUID().uuidString, name: try checkedName(name), mode: source.mode, rules: source.rules)
        copies = (copies ?? []) + [copy]
        return copy.id
    }
    public mutating func renamePage(_ id: String, name: String) throws {
        let index = try copyIndex(id)
        let label = try checkedName(name, excluding: id)
        copies?[index].name = label
    }
    public mutating func deletePage(_ id: String) throws {
        let index = try copyIndex(id)
        guard activeCopyID != id else { throw FlowError("请先切换到其他规则页。") }
        copies?.remove(at: index)
    }
    public mutating func editPage(_ id: String, rules: [RoutingRule]) throws {
        guard rules.count <= 2000 else { throw FlowError("每页最多支持 2000 条规则。") }
        _ = try Routing.rules(rules)
        if id == RoutingMode.bypass.rawValue {
            self.rules = rules
        } else {
            let index = try copyIndex(id)
            copies?[index].rules = rules
        }
    }
    private var links: TestLinks?
    public var testLinks: TestLinks {
        get { links ?? TestLinks() }
        set { links = newValue }
    }
    public var profile: Profile {
        let page = activePage
        var sources = entries.compactMap(\.data)
        if !manualNodes.isEmpty {
            // A single local provider keeps subscription numbering intact.
            sources.append(Data(manualNodes.map(\.link).joined(separator: "\n").utf8))
        }
        return Profile(sources: sources, rules: page.rules, selection: selection, mode: page.mode)
    }
    public init() {}
    public static var folder: URL { URL.applicationSupportDirectory.appendingPathComponent("cn.astation.mihomo") }

    public static func read(at folder: URL = folder) throws -> Library {
        let path = folder.appendingPathComponent("Library.plist")
        guard FileManager.default.fileExists(atPath: path.path) else { return Library() }
        return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    public func save(at folder: URL = folder) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let path = folder.appendingPathComponent("Library.plist")
        try PropertyListEncoder().encode(self).write(to: path, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    @discardableResult
    public mutating func addFeeds(_ feeds: [Feed]) throws -> Int {
        var links = Set(entries.map { $0.feed.link })
        let additions = feeds.filter { !$0.link.isEmpty && links.insert($0.link).inserted }
        guard !additions.isEmpty else { throw FlowError("订阅已存在或链接为空。") }
        entries.append(contentsOf: additions.map { Entry(feed: $0) })
        return additions.count
    }

    @discardableResult
    public mutating func editFeed(_ id: UUID, name: String, link: String, agent: String) throws -> Entry {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw FlowError("找不到此订阅。")
        }
        let next = Feed(id: id, name: name, link: link, agent: agent)
        guard !next.link.isEmpty else { throw FlowError("请输入订阅链接。") }
        guard !entries.contains(where: { $0.id != id && $0.feed.link == next.link }) else {
            throw FlowError("此链接已用于其他订阅。")
        }
        let old = entries[index].feed
        if old.link != next.link || old.agent != next.agent {
            entries[index].sourceChanged = true
        }
        entries[index].feed = next
        return entries[index]
    }

    public func dueFeeds(at date: Date = Date()) -> [Feed] {
        guard hours > 0 else { return [] }
        return entries.compactMap { entry in
            guard !entry.needsManualRefresh, let updated = entry.updated,
                  date.timeIntervalSince(updated) >= Double(hours) * 3600
            else { return nil }
            return entry.feed
        }
    }

    public mutating func addNode(_ node: ManualNode) throws {
        guard !manualNodes.contains(where: { $0.link == node.link }) else {
            throw FlowError("此节点已添加。")
        }
        localNodes = manualNodes + [node]
    }

    public mutating func removeNode(_ id: UUID) {
        localNodes?.removeAll { $0.id == id }
    }

    public func refreshing(_ feeds: [Feed], resources: URL, binary: URL? = nil,
                           using download: (Feed) async throws -> Data = FeedLoader.download)
        async throws -> (library: Self, failures: Int) {
        var candidate = self
        var changes = [Int]()
        var firstFailure: Error?
        for requested in feeds {
            guard let index = entries.firstIndex(where: { $0.id == requested.id }) else {
                throw FlowError("找不到此订阅。")
            }
            let feed = entries[index].feed
            do {
                candidate.entries[index] = Entry(feed: feed, data: try await download(feed))
                changes.append(index)
            } catch {
                try Task.checkCancellation()
                if firstFailure == nil { firstFailure = error }
            }
        }
        guard !changes.isEmpty else { throw firstFailure ?? FlowError("没有可刷新的订阅。") }
        do {
            let next = try candidate.validated(resources: resources, binary: binary, previous: self)
            return (next, feeds.count - changes.count)
        } catch where changes.count > 1 {
            // An HTTP 200 may still contain an invalid provider. Isolate bad
            // downloads offline without fetching again or reloading live TUN.
            var accepted = self
            var count = 0
            for index in changes {
                try Task.checkCancellation()
                var trial = accepted
                trial.entries[index] = candidate.entries[index]
                if let next = try? trial.validated(resources: resources, binary: binary, previous: accepted) {
                    accepted = next
                    count += 1
                }
            }
            guard count > 0 else { throw error }
            return (accepted, feeds.count - count)
        }
    }

    // When a pending subscription gets its first nodes, subsequent providers may
    // change prefixes. Match the selected node within its original subscription.
    private func selectedFeedNode(from previous: Library) -> String? {
        guard let name = previous.selection, var offset = previous.nodes.firstIndex(of: name) else { return nil }
        var oldIndex = 0
        for entry in previous.entries where !entry.pending {
            if offset < entry.count {
                let active = entries.filter { !$0.pending }
                guard let newIndex = active.firstIndex(where: { $0.id == entry.id }), newIndex != oldIndex else {
                    return nil
                }
                let before = oldIndex == 0 ? "" : "[\(oldIndex + 1)] "
                let after = newIndex == 0 ? "" : "[\(newIndex + 1)] "
                let renamed = after + name.dropFirst(before.count)
                return name.hasPrefix(before) && nodes.contains(renamed) ? renamed : nil
            }
            offset -= entry.count
            oldIndex += 1
        }
        return nil
    }

    public func validated(resources: URL, binary: URL? = nil, previous: Library? = nil) throws -> Self {
        var result = self
        let candidate = profile
        if candidate.sources.isEmpty {
            result.nodes = []
            result.selection = nil
        } else {
            let engine = try Engine(resources: resources, tun: false, binary: binary)
            defer { engine.stop() }
            let state = try engine.apply(candidate)
            result.nodes = state.nodes
            result.selection = previous.flatMap { result.selectedFeedNode(from: $0) } ?? state.selection
            let active = entries.indices.filter { !entries[$0].pending }
            for (index, count) in zip(active, state.counts) { result.entries[index].count = count }
            if !manualNodes.isEmpty {
                guard state.counts.last == manualNodes.count, state.nodes.count == state.counts.reduce(0, +) else {
                    throw FlowError("无法识别单个节点，请检查分享链接。")
                }
                let names = state.nodes.suffix(manualNodes.count)
                for (index, name) in zip(manualNodes.indices, names) {
                    guard !name.contains("://"), name.rangeOfCharacter(from: .controlCharacters) == nil,
                          !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw FlowError("请输入有效的节点名称。")
                    }
                    // Subscription count changes can renumber the local provider.
                    if selection == manualNodes[index].name { result.selection = name }
                    result.localNodes?[index].name = name
                }
            }
        }
        return result
    }
}
