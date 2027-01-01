import FlowKit
import Foundation
import CryptoKit

public struct Event: Codable, Sendable {
    public let timestamp: Date
    public let level: String
    public let message: String
    public let connection: Activity?
}

final class LogFile<Record: Codable> {
    private let path: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var lines = [Data]()

    init(folder: URL, name: String) {
        let directory = folder.appendingPathComponent("Agent")
        path = directory.appendingPathComponent(name + ".jsonl")
        let date = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        encoder.dateEncodingStrategy = .custom { value, encoder in
            var container = encoder.singleValueContainer()
            // Keep the order of events from different files within the same millisecond.
            let fraction = value.timeIntervalSince1970 - floor(value.timeIntervalSince1970)
            let nanos = String(format: ".%09dZ", Int(fraction * 1_000_000_000))
            try container.encode(value.ISO8601Format().dropLast() + nanos)
        }
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            return try date.parse(value)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if !fm.fileExists(atPath: path.path) {
                try Data().write(to: path, options: .withoutOverwriting)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch {
            // Logging must remain available in memory when storage is unavailable.
        }
    }

    func read() -> [Record] {
        guard let data = try? Data(contentsOf: path) else { return [] }
        lines.removeAll()
        return data.split(separator: 10).suffix(500).compactMap { line in
            guard let item = try? decoder.decode(Record.self, from: line) else { return nil }
            lines.append(line)
            return item
        }
    }

    func write(_ records: [Record], appending: Bool = false) throws {
        let encoded = try records.suffix(500).map(encoder.encode)
        lines = appending ? Array((lines + encoded).suffix(500)) : encoded
        var data = Data()
        for line in lines {
            data.append(line)
            data.append(10)
        }
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    // Persist only replay protection here, separate from the readable JSONL history.
    private var checkpoint: URL {
        path.deletingLastPathComponent().appendingPathComponent("." + path.lastPathComponent + ".state")
    }

    func restore<State: Decodable>(_ type: State.Type) -> State? {
        guard let data = try? Data(contentsOf: checkpoint) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func save<State: Encodable>(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: checkpoint, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: checkpoint.path)
    }
}

public final class EventLog {
    private let info: LogFile<Event>
    private let errors: LogFile<Event>
    private var events: [Event]
    private var active: Set<Data>

    public init(folder: URL = Library.folder) {
        info = LogFile(folder: folder, name: "info")
        errors = LogFile(folder: folder, name: "error")
        events = (info.read() + errors.read()).sorted { $0.timestamp < $1.timestamp }
        active = info.restore(Set<Data>.self) ?? []
        active.formUnion(events.compactMap { $0.connection.map { Self.key($0.id) } })
    }

    public func record(_ message: String, level: String = "info") {
        recordBatch([message], level: level)
    }

    public func recordBatch(_ messages: [String], level: String) {
        let category = level.lowercased() == "error" ? "error" : "info"
        append(messages.suffix(500).map {
            Event(timestamp: Date(), level: category, message: Self.clean($0, limit: 512), connection: nil)
        })
    }

    private static func key(_ id: String) -> Data {
        Data(SHA256.hash(data: Data(id.utf8)))
    }

    @discardableResult
    public func ingestConnections(_ snapshot: [Activity]) -> Bool {
        var current = Set<Data>()
        var fresh = [Event]()
        for var item in snapshot where !item.id.isEmpty {
            let id = Self.key(item.id)
            guard current.insert(id).inserted, !active.contains(id) else { continue }
            if item.app != nil { item.process = nil }
            let fields = [item.app ?? item.process ?? "", item.host, item.ip, item.via, item.rule]
            let clean = fields.map { Self.clean($0, limit: 256) }
            let message = clean.filter { !$0.isEmpty }.joined(separator: " · ")
            let safe = clean == fields && Self.clean(item.id, limit: 128) == item.id
            fresh.append(Event(timestamp: item.timestamp, level: "info", message: "连接 " + String(message.prefix(509)),
                               connection: safe ? item : nil))
        }
        if current != active {
            active = current
            try? info.save(active)
        }
        append(fresh)
        return !fresh.isEmpty
    }

    private func append(_ batch: [Event]) {
        guard let level = batch.first?.level else { return }
        let file = level == "error" ? errors : info
        let ordered = batch.sorted { $0.timestamp < $1.timestamp }
        let previous = events.filter { $0.level == level }
        let chronological = (previous.last?.timestamp ?? .distantPast) <= ordered[0].timestamp
        var rows = previous + ordered
        if !chronological { rows.sort { $0.timestamp < $1.timestamp } }
        events.removeAll { $0.level == level }
        events.append(contentsOf: rows.suffix(500))
        events.sort { $0.timestamp < $1.timestamp }
        try? file.write(chronological ? ordered : rows, appending: chronological)
    }

    public func clear() throws {
        try info.save(active)
        try info.write([])
        events.removeAll { $0.level == "info" }
        try errors.write([])
        events.removeAll()
    }

    public func recent(limit: Int, filter: String?) -> [Event] {
        let search = filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Array(events.reversed().lazy.filter {
            search.isEmpty || $0.level.localizedCaseInsensitiveContains(search)
                || $0.message.localizedCaseInsensitiveContains(search)
        }.prefix(max(0, limit)))
    }

    private static func clean(_ raw: String, limit: Int) -> String {
        let text = String(raw.unicodeScalars.prefix(4096))
        let redacted = text.replacingOccurrences(
            of: #"(?i)(?:[a-z][a-z0-9+.-]{0,31}(?::|%3a))?(?:\\?/|%2f){2}\S*"#,
            with: "[redacted]", options: .regularExpression)
        return String(redacted.components(separatedBy: .controlCharacters).joined(separator: " ").prefix(limit))
    }
}
