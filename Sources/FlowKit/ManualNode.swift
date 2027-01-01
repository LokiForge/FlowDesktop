import Foundation

public struct ManualNode: Codable, Identifiable, Sendable {
    public let id: UUID
    let link: String
    // Assigned after validation, including any prefix or suffix added by Mihomo.
    public internal(set) var name = ""

    public init(link: String, name: String = "") throws {
        let invalid = FlowError("请粘贴一条有效的节点分享链接。")
        let forbidden = CharacterSet.controlCharacters.union(.newlines)
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 16 * 1024, text.rangeOfCharacter(from: forbidden) == nil,
              text.range(of: "%(00|0a|0d)", options: [.regularExpression, .caseInsensitive]) == nil else { throw invalid }
        guard let separator = text.range(of: "://") else { throw invalid }
        let scheme = text[..<separator.lowerBound].lowercased()
        let parts = text[separator.upperBound...].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let body = String(parts[0])
        guard ["vless", "vmess", "ss", "trojan", "hysteria", "hysteria2", "hy2", "tuic", "socks", "socks5"].contains(scheme),
              !body.isEmpty, !body.contains(where: \.isWhitespace) else { throw invalid }

        id = UUID()
        func label(_ original: String?) throws -> String {
            let raw = name.allSatisfy { $0 == " " } ? (original ?? "") : name
            guard raw.utf8.count <= 256, raw.rangeOfCharacter(from: forbidden) == nil, !raw.contains("://") else {
                throw FlowError("请使用简短的节点名称，不要包含链接或控制字符。")
            }
            let value = raw.trimmingCharacters(in: .whitespaces)
            // Mihomo numbers repeated names within a provider. A stable fallback
            // also lets us recognize a second paste of the same unnamed link.
            return value.isEmpty ? scheme.uppercased() : value
        }

        // Classic VMess stores its label inside the Base64-encoded JSON payload.
        if scheme == "vmess", !body.contains("@") {
            var encoded = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
            guard let data = Data(base64Encoded: encoded),
                  var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid }
            fields["ps"] = try label(fields["ps"] as? String)
            guard let updated = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) else { throw invalid }
            self.link = "vmess://" + updated.base64EncodedString()
        } else {
            let fragment = parts.count == 2 ? String(parts[1]) : ""
            let title = try label(fragment.removingPercentEncoding ?? fragment)
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard let encoded = title.addingPercentEncoding(withAllowedCharacters: allowed) else { throw invalid }
            self.link = "\(scheme)://\(body)#\(encoded)"
        }
    }
}
