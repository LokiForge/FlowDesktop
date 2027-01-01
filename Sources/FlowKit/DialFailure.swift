import Foundation

public struct DialFailure: Identifiable, Codable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let host: String
    public let port: Int
    public let reason: String
    public let rule: String
    public let network: String
    public var process: String?
    public var app: String?
    public var pid: Int32?
    public var sourceDescription: String {
        let name = app ?? process ?? "来源未知"
        return pid.map { "\(name) · PID \($0)" } ?? name
    }
    var endpoint: SourceEndpoint?
    private enum CodingKeys: String, CodingKey {
        case id, timestamp, host, port, reason, rule, network, process, app, pid
    }

    public init(id: UUID = UUID(), timestamp: Date = Date(), host: String, port: Int,
                reason: String, rule: String, network: String, process: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.host = host
        self.port = port
        self.reason = reason
        self.rule = rule
        self.network = network
        if let process {
            let source = ProcessIdentity.source(["processPath": process])
            self.app = source.app
            self.process = source.process
        }
    }

    // Match the exact warning prefix. A node name or an error string containing
    // "dial DIRECT" is not evidence that Mihomo actually tried a direct connection.
    private static let warning = try! NSRegularExpression(pattern:
        #"^time="([0-9T:Z.+-]{19,40})" level=warning msg="\[(TCP|UDP)\] dial DIRECT (?:\(match ([a-zA-Z0-9_.:/-]{1,300})\) )?([^"\r\n]{1,512}?) --> (\[[0-9A-Fa-f:.]+\]|[a-zA-Z0-9_.-]{1,254}):([0-9]{1,5}) error: (.+)"$"#)

    static func parse(_ line: String) -> Self? {
        guard let match = warning.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func field(_ i: Int) -> String {
            guard let range = Range(match.range(at: i), in: line) else { return "" }
            return String(line[range])
        }
        guard let port = Int(field(6)), (1...65535).contains(port) else { return nil }
        let host = field(5).trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        // SourceDetail is IP:port(name). Names can contain more parentheses.
        let source = field(4)
        var process: String?
        if source.hasSuffix(")"), let open = source.firstIndex(of: "("),
           let port = source[..<open].split(separator: ":").last, UInt16(port) != nil {
            process = String(source[open...].dropFirst().dropLast())
        }
        let rule = field(3)
        let time = field(1)
        let stamp = try? Date.ISO8601FormatStyle(includingFractionalSeconds: time.contains(".")).parse(time)
        var event = Self(timestamp: stamp ?? Date(), host: host, port: port, reason: classify(field(7)),
                    rule: rule.hasSuffix("/") ? String(rule.dropLast()) : rule, network: field(2), process: process)
        let address = source.prefix { $0 != "(" }
        if let sep = address.lastIndex(of: ":"), let sourcePort = UInt16(address[address.index(after: sep)...]) {
            event.endpoint = SourceEndpoint(ip: String(address[..<sep]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                                            port: sourcePort, udp: event.network == "UDP")
        }
        return event
    }

    private static func classify(_ message: String) -> String {
        let error = message.lowercased()
        if ["dns", "lookup ", "resolve", "no such host", "no ip address"].contains(where: error.contains) {
            return "DNS 解析失败"
        }
        if error.contains("refused") { return "连接被拒绝" }
        if error.contains("reset") { return "连接被重置" }
        if ["timeout", "timed out", "deadline exceeded"].contains(where: error.contains) { return "连接超时" }
        if error.contains("network is unreachable") { return "网络不可达" }
        if error.contains("no route") || error.contains("host is unreachable") { return "主机不可达" }
        if error.contains("permission denied") || error.contains("not permitted") { return "权限不足" }
        if error.contains("canceled") || error.contains("cancelled") { return "连接已取消" }
        return "直连失败"
    }
}

final class DialFailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var records = [DialFailure?](repeating: nil, count: 100)
    private var next = 0
    private var pending = Data()
    private var discarding = false

    func consume(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        // A pipe read can contain part of a line, many lines or no newline at all.
        for byte in data {
            if byte == 10 {
                if !discarding, let record = DialFailure.parse(String(decoding: pending, as: UTF8.self)) {
                    records[next] = record
                    next = (next + 1) % records.count
                }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if pending.count >= 8192 {
                pending.removeAll(keepingCapacity: true)
                discarding = true
            } else if !discarding {
                pending.append(byte)
            }
        }
    }

    func snapshot() -> [DialFailure] {
        lock.lock()
        defer { lock.unlock() }
        return records.indices.compactMap { records[(next + records.count - 1 - $0) % records.count] }
    }
}
