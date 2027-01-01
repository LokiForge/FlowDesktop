import Foundation

public struct TestLinks: Codable, Sendable {
    public private(set) var items = ["https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"]
    public private(set) var index = 0
    public var selected: String { items[index] }

    public init() {}
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let items = try values.decode([String].self, forKey: .items)
        let index = try values.decode(Int.self, forKey: .index)
        guard items.indices.contains(index) else { throw FlowError("测试链接索引无效。") }
        self.items = items
        self.index = index
    }

    public mutating func choose(_ item: String) {
        if let i = items.firstIndex(of: item) { index = i }
    }

    public mutating func save(_ input: String, replacing original: String? = nil) throws {
        let url = try LinkProbe.parse(input).absoluteString
        if url == original { return }
        guard !items.contains(url) else { throw FlowError("已存在相同的测试链接。") }
        if let original, let i = items.firstIndex(of: original) {
            items[i] = url
        } else {
            items.append(url)
            index = items.count - 1
        }
    }

    public mutating func remove(_ item: String) {
        guard items.count > 1, let i = items.firstIndex(of: item) else { return }
        items.remove(at: i)
        if i < index { index -= 1 }
        else if i == index { index = 0 }
    }
}
