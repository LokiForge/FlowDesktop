import Foundation

enum ProcessIdentity {
    static func name(_ raw: String?) -> String? {
        guard let raw, !raw.contains("://"), !raw.contains("\\"),
              !raw.contains("@"), !raw.contains("?"), !raw.contains("#"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let last = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces)
        guard !["", ".", "..", "/", "unknown", "-"].contains(last.lowercased()),
              last.utf8.count <= 255 else { return nil }
        return last
    }

    static func source(_ metadata: [String: Any]) -> (process: String?, app: String?) {
        let path = metadata["processPath"] as? String
        let process = name(metadata["process"] as? String) ?? name(path)
        // The outer bundle owns helper executables in nested .app bundles.
        guard let path, path.hasPrefix("/"), !path.contains("://"),
              let bundle = path.split(separator: "/").first(where: { $0.hasSuffix(".app") })
        else { return (process, nil) }
        guard let app = name(String(bundle.dropLast(4))) else { return (process, nil) }
        return (nil, app)
    }
}
