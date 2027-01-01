import FlowKit
import Foundation

public final class FailureArchive {
    private let file: LogFile<DialFailure>
    private var cutoff: Date
    public private(set) var records: [DialFailure]

    public init(folder: URL = Library.folder) {
        file = LogFile(folder: folder, name: "direct-failures")
        cutoff = file.restore(Date.self) ?? .distantPast
        records = file.read().reversed()
    }

    @discardableResult
    public func ingest(_ snapshot: [DialFailure]) -> [DialFailure] {
        guard !snapshot.isEmpty else { return [] }
        var seen = Set(records.map(\.id))
        let fresh = snapshot.filter { $0.timestamp > cutoff && seen.insert($0.id).inserted }
            .sorted { $0.timestamp > $1.timestamp }
        guard !fresh.isEmpty else { return [] }
        records = Array((fresh + records).sorted { $0.timestamp > $1.timestamp }.prefix(500))
        try? file.write(records.reversed())
        return fresh
    }

    public func clear() throws {
        let now = Date()
        try file.save(now)
        try file.write([])
        records.removeAll()
        cutoff = now
    }
}
