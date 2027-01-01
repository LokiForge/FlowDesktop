import Foundation
import CryptoKit
import FlowKit

public final class SharedFiles {
    public struct Edit {
        public let library: Library
        let hash: String
    }
    private let directory: URL
    private var config: URL { directory.appendingPathComponent("config.json") }
    private let fm = FileManager.default
    private let encoder: JSONEncoder
    private var seen: String?
    private var accepted: String?
    private var problem: String?
    private var published: EditableConfig?

    public init(folder: URL = Library.folder) {
        directory = folder.appendingPathComponent("Agent")
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func write<T: Encodable>(_ value: T, to name: String) throws -> String {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(name)
        let data = try encoder.encode(value) + Data([10])
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return digest(data)
    }

    private func readConfig() throws -> Data? {
        guard fm.fileExists(atPath: config.path) else { return nil }
        let attrs = try fm.attributesOfItem(atPath: config.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size <= 4_194_304 else {
            throw FlowError("config.json 必须是 4 MB 以内的普通文件。")
        }
        return try Data(contentsOf: config)
    }

    public func publish(_ library: Library, delays: [String: Int]) throws {
        struct Node: Encodable { let name: String; let selected: Bool; let delayMS: Int? }
        _ = try write(library.nodes.map {
            Node(name: $0, selected: $0 == library.selection, delayMS: delays[$0])
        }, to: "nodes.json")
        let next = EditableConfig(library)
        let current = try readConfig()
        // Preserve unprocessed edits, including edits made while Flow was offline.
        if let current {
            let hash = digest(current)
            if hash != accepted {
                if let onDisk = try? JSONDecoder().decode(EditableConfig.self, from: current), onDisk == next {
                    seen = hash
                    accepted = hash
                    published = next
                    problem = nil
                }
                return
            }
            if next == published { return }
        }
        let hash = try write(next, to: "config.json")
        accepted = hash
        seen = hash
        published = next
        problem = nil
    }

    public func pending(for library: Library) throws -> Edit? {
        guard let data = try readConfig() else {
            accepted = nil
            seen = nil
            try publish(library, delays: [:])
            return nil
        }
        let hash = digest(data)
        guard hash != seen else { return nil }
        seen = hash
        do {
            let payload = try JSONDecoder().decode(EditableConfig.self, from: data)
            return Edit(library: try payload.applying(to: library), hash: hash)
        } catch is DecodingError {
            throw FlowError("config.json 格式或字段错误，仍使用原配置。")
        }
    }

    public func accept(_ edit: Edit) {
        accepted = edit.hash
        published = EditableConfig(edit.library)
        problem = nil
    }
    public func reject(_ error: Error) {
        problem = (error as? LocalizedError)?.errorDescription ?? "文件读取或应用失败。"
    }
    public func status(_ library: Library, connected: Bool, running: Bool = true) throws {
        struct Status: Encodable {
            let timestamp: Date
            let running, connected: Bool
            let activePage: String
            let selectedNode: String?
            let appliedSHA256: String?
            let error: String?
        }
        _ = try write(Status(timestamp: Date(), running: running, connected: connected,
                             activePage: library.activePage.name, selectedNode: library.selection,
                             appliedSHA256: accepted, error: problem), to: "status.json")
    }
}
