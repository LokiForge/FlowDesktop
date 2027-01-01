import Foundation
import FlowKit

/// Only fields intended for direct editing belong here. Subscription data stays in Library.
public struct EditableConfig: Codable, Equatable, Sendable {
    private let selectedNode: String?
    private let activePage: String
    private let pages: [Page]

    public init(_ library: Library) {
        selectedNode = library.selection
        activePage = library.activePage.name
        pages = library.rulePages.map(Page.init)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
        selectedNode = try fields.decodeIfPresent(String.self, forKey: .selectedNode)
        activePage = try fields.decode(String.self, forKey: .activePage)
        pages = try fields.decode([Page].self, forKey: .pages)
    }

    private struct Page: Codable, Equatable, Sendable {
        let name: String
        let mode: RoutingMode
        let rules: [Rule]

        init(_ page: RulePage) {
            name = page.name
            mode = page.mode
            rules = page.rules.map(Rule.init)
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
            name = try fields.decode(String.self, forKey: .name)
            mode = try fields.decode(RoutingMode.self, forKey: .mode)
            rules = try fields.decode([Rule].self, forKey: .rules)
        }
    }

    private struct Rule: Codable, Equatable, Sendable {
        let value: String
        let decision: Decision

        init(_ rule: RoutingRule) {
            value = rule.value
            decision = rule.decision
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.strictContainer(keyedBy: CodingKeys.self)
            value = try fields.decode(String.self, forKey: .value)
            decision = try fields.decode(Decision.self, forKey: .decision)
        }
    }

    public func applying(to base: Library) throws -> Library {
        var next = base
        if let selectedNode {
            guard base.nodes.contains(selectedNode) else { throw FlowError("找不到指定的节点，请核对节点名称。") }
            next.selection = selectedNode
        }
        var names = Set<String>()
        for page in pages {
            guard !page.name.isEmpty, page.name == page.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  names.insert(page.name.lowercased()).inserted else {
                throw FlowError("规则页名称不得为空、重复或含首尾空格。")
            }
        }
        guard pages.contains(where: { $0.name == activePage }) else { throw FlowError("找不到指定的当前规则页。") }

        // Work on a copy so removing or renaming the active page is atomic.
        next.mode = .bypass
        var retained: [String: String] = [:]
        for original in base.rulePages {
            if pages.contains(where: { $0.name == original.name && $0.mode == original.mode }) {
                retained[original.name] = original.id
            } else if original.isBuiltin {
                throw FlowError("请保留绕过大陆、全局、直连三个内置页及原有模式。")
            } else {
                try next.deletePage(original.id)
            }
        }
        for page in pages {
            let id = try retained[page.name] ?? next.duplicatePage(page.mode.rawValue, name: page.name)
            if page.name == RoutingMode.global.rawValue || page.name == RoutingMode.direct.rawValue {
                guard page.rules.isEmpty else { throw FlowError("全局和直连内置页不可添加规则，请编辑副本。") }
            } else {
                let rules = try page.rules.map { try RoutingRule($0.value, decision: $0.decision) }
                try next.editPage(id, rules: rules)
            }
            if page.name == activePage { try next.activatePage(id) }
        }
        return next
    }
}

// Codable normally skips misspelled keys. Check the original keys at every nesting level.
private struct Field: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension Decoder {
    func strictContainer<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let raw = try container(keyedBy: Field.self)
        guard raw.allKeys.allSatisfy({ Key(stringValue: $0.stringValue) != nil }) else {
            throw FlowError("配置包含未知字段，请检查拼写。")
        }
        return try container(keyedBy: type)
    }
}
