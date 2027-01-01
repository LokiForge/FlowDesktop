import Foundation
import SQLite3

public struct Feed: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public let link: String
    public var url: URL? { URL(string: link) }
    public var agent: String

    /// Save the user's input verbatim, apart from whitespace around the link.
    /// Only a refresh needs a usable network address.
    public init(name: String, link: String, agent: String = "") {
        self.init(id: UUID(), name: name, link: link, agent: agent)
    }

    init(id: UUID, name: String, link: String, agent: String) {
        self.id = id
        self.link = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = self.link.lowercased().hasPrefix("https://") ? URL(string: self.link)?.host : nil
        let fallback = host.flatMap { $0.isEmpty ? nil : $0 } ?? "订阅"
        self.name = label.isEmpty || label.contains("://") ? fallback : label
        self.agent = agent.trimmingCharacters(in: .whitespaces)
    }

    public init(name: String, url: URL, agent: String = "") throws {
        self.init(name: name, link: url.absoluteString, agent: agent)
        _ = try validatedURL()
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        agent = try fields.decode(String.self, forKey: .agent)
        if let text = try fields.decodeIfPresent(String.self, forKey: .link) {
            link = text
        } else {
            // Previously the property list stored a Foundation URL.
            enum Legacy: String, CodingKey { case url }
            link = try decoder.container(keyedBy: Legacy.self).decode(URL.self, forKey: .url).absoluteString
        }
    }

    fileprivate static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil && (1...65535).contains(url.port ?? 443)
    }

    fileprivate func validatedURL() throws -> URL {
        guard let url, Self.accepts(url) else { throw FeedError.invalidLink }
        guard agent.utf8.allSatisfy({ (32...126).contains($0) }) else { throw FeedError.invalidAgent }
        return url
    }
}

private enum FeedError: LocalizedError {
    case database, noFeeds, invalidLink, invalidAgent, network, status(Int), tooLarge, invalidData

    var errorDescription: String? {
        switch self {
        case .database: return "无法读取 v2rayN 的订阅数据库，请手动添加订阅。"
        case .noFeeds: return "v2rayN 中没有可导入的已启用 HTTPS 订阅。"
        case .invalidLink: return "请输入有效的 HTTPS 订阅链接。"
        case .invalidAgent: return "订阅的 User-Agent 含有无效字符。"
        case .network: return "无法连接订阅服务器，请检查网络后重试。"
        case .status(let code): return "订阅服务器返回 HTTP \(code)，请检查链接是否有效。"
        case .tooLarge: return "订阅文件超过 8 MB。"
        case .invalidData: return "订阅内容为空或格式错误，请检查订阅链接。"
        }
    }
}

public enum FeedLoader {
    public static func fromV2RayN() throws -> [Feed] {
        let database = URL.applicationSupportDirectory
            .appending(path: "v2rayN/guiConfigs/guiNDB.db")
        return try readFeeds(at: database)
    }

    static func readFeeds(at url: URL) throws -> [Feed] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw FeedError.database
        }
        sqlite3_busy_timeout(database, 500)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT Remarks, Url, UserAgent FROM SubItem WHERE Enabled = 1 ORDER BY Sort"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            throw FeedError.database
        }
        func column(_ index: Int32) -> String {
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }
        var result: [Feed] = []
        var seen = Set<URL>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let link = column(1).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: link),
                      let feed = try? Feed(name: column(0), url: url, agent: column(2)),
                      seen.insert(url).inserted else { continue }
                result.append(feed)
            case SQLITE_DONE:
                guard !result.isEmpty else { throw FeedError.noFeeds }
                return result
            default:
                throw FeedError.database
            }
        }
    }

    public static func download(_ feed: Feed) async throws -> Data {
        try await download(feed, configuration: .ephemeral)
    }

    static func download(_ feed: Feed, configuration: URLSessionConfiguration) async throws -> Data {
        // Recheck decoded or edited feeds, including values that bypassed the initializer.
        let url = try feed.validatedURL()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 45
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(feed.agent.isEmpty ? "mihomo" : feed.agent, forHTTPHeaderField: "User-Agent")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw FeedError.network }
            guard http.statusCode == 200 else { throw FeedError.status(http.statusCode) }
            let limit = 8 * 1024 * 1024
            guard http.expectedContentLength <= limit else { throw FeedError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw FeedError.tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard let first = data.first(where: { $0 > 32 }), first != UInt8(ascii: "<"), !data.contains(0) else {
                throw FeedError.invalidData
            }
            return data
        } catch let error as FeedError {
            throw error
        } catch {
            // Foundation network errors may include the private subscription URL.
            try Task.checkCancellation()
            throw FeedError.network
        }
    }
}

private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Feed.accepts) == true ? request : nil)
    }
}
