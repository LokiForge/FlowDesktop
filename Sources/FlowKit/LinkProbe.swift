import Foundation
import Network

public enum LinkProbe {
    public static func parse(_ raw: String) throws -> URL {
        let invalid = FlowError("请输入有效的 HTTP 或 HTTPS 地址，不要包含用户名或密码。")
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard raw.utf8.count <= 2048, raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.contains(where: \.isWhitespace), !text.contains("\\") else { throw invalid }
        let address = String(text.prefix { $0 != "#" })
        let lower = address.lowercased()
        let absolute = lower.hasPrefix("http://") || lower.hasPrefix("https://")
        let candidate = absolute ? address : "https://" + address
        let authority = candidate.dropFirst(lower.hasPrefix("http://") ? 7 : 8).prefix { $0 != "/" && $0 != "?" }
        guard !authority.contains("%"), !authority.contains("@"),
              let url = URL(string: candidate), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 2048,
              address.range(of: "%(?![0-9a-f]{2})|%(00|0a|0d)", options: [.regularExpression, .caseInsensitive]) == nil
        else { throw invalid }
        if authority.last != "]", let colon = authority.lastIndex(of: ":") {
            let port = authority[authority.index(after: colon)...]
            guard port.allSatisfy(\.isNumber), let value = UInt16(port), value > 0,
                  url.port == Int(value) else { throw invalid }
            if !absolute && ["http", "https", "javascript", "file", "data", "ftp", "mailto"].contains(host.lowercased()) {
                throw invalid
            }
        }
        if host.contains(":") {
            guard IPv6Address(host) != nil else { throw invalid }
        } else if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard IPv4Address(host)?.debugDescription == host else { throw invalid }
        } else {
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !domain.isEmpty, domain.utf8.count <= 253 else { throw invalid }
            for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
                guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                      label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { throw invalid }
            }
        }
        return url
    }
}
