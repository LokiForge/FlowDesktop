import FlowControl
import FlowKit
import SwiftUI

struct LogView: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var copied: String?
    @State private var confirmingClear = false

    private enum Filter: String, CaseIterable {
        case all = "全部", info, error
    }

    private struct Row: Identifiable {
        let id: String
        let timestamp: Date
        let level: String
        let message: String
        let failure: DialFailure?
        let connection: Activity?

        var source: String? {
            if let connection {
                return connection.app ?? connection.process ?? "来源未知"
            }
            if let failure { return failure.app ?? failure.process ?? "来源未知" }
            return nil
        }

        var target: String? {
            if let connection { return connection.host.isEmpty ? connection.ip : connection.host }
            return failure?.host
        }

        var detail: String {
            if let connection {
                let path = connection.isDirect ? "直连" : "代理 · \(connection.via)"
                return [connection.host.isEmpty ? "" : connection.ip, path, connection.rule]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            }
            guard let failure else { return "" }
            return ["直连失败", failure.network.uppercased(), failure.rule, failure.reason,
                    failure.pid.map { "PID \($0)" } ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private var matches: [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = model.events.enumerated().compactMap { index, event -> Row? in
            if event.level == "error" && event.message.hasPrefix("直连失败 ") { return nil }
            if let connection = event.connection {
                return Row(id: "connection-\(connection.id)", timestamp: event.timestamp, level: "info",
                           message: connection.host.isEmpty ? connection.ip : connection.host,
                           failure: nil, connection: connection)
            }
            return Row(id: "\(event.timestamp.timeIntervalSinceReferenceDate)-\(index)-\(event.level)",
                       timestamp: event.timestamp, level: event.level, message: event.message,
                       failure: nil, connection: nil)
        }
        rows += model.failures.map { failure in
            let host = failure.host.contains(":") ? "[\(failure.host)]" : failure.host
            return Row(id: failure.id.uuidString, timestamp: failure.timestamp,
                       level: "error", message: "\(host):\(failure.port)", failure: failure, connection: nil)
        }
        return rows.filter { row in
            let visible = filter == .all || filter.rawValue == row.level
            return visible && (term.isEmpty || [row.level, row.source ?? "", row.message, row.detail].contains { $0.localizedCaseInsensitiveContains(term) })
        }.sorted { $0.timestamp > $1.timestamp }
    }

    var body: some View {
        let rows = matches
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Picker("日志类型", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                TextField("搜索应用、进程、PID、域名、IP 或规则", text: $query)
                    .textFieldStyle(.roundedBorder)
                if !query.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                        .foregroundStyle(.secondary).help("清除搜索")
                }
                Text("\(rows.count) 条").monospacedDigit().foregroundStyle(.secondary).fixedSize()
                Button("清空日志", systemImage: "trash") { confirmingClear = true }
                    .labelStyle(.iconOnly).help("清空全部日志和连接记录")
                    .disabled(model.events.isEmpty && model.failures.isEmpty)
            }
            List(rows) { row in
                HStack(spacing: 12) {
                    Text(row.timestamp, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                        .help(row.timestamp.formatted())
                    Text(row.level).font(.callout.weight(.medium))
                        .foregroundStyle(row.failure != nil ? Color.orange : row.level == "error" ? .red : .secondary)
                        .frame(width: 38, alignment: .leading)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            if let source = row.source {
                                Text(source).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                                    .frame(maxWidth: 172, alignment: .leading)
                                    .foregroundStyle(source == "来源未知" ? Color.secondary : Color.primary)
                                    .textSelection(.enabled).help(source)
                            }
                            Text(row.message).lineLimit(2).truncationMode(.middle)
                                .textSelection(.enabled).help(row.message)
                        }
                        if !row.detail.isEmpty {
                            Text(row.detail).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled).help(row.detail)
                        }
                    }
                    Spacer(minLength: 0)
                    if let target = row.target, !target.isEmpty {
                        Button("复制域名或 IP", systemImage: copied == row.id ? "checkmark" : "doc.on.doc") {
                            let clipboard = NSPasteboard.general
                            clipboard.clearContents()
                            if clipboard.setString(target, forType: .string) { copied = row.id }
                        }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                        .frame(width: 22).help(copied == row.id ? "已复制" : "复制域名或 IP")
                    }
                }
                .padding(.vertical, 5)
            }
            .listStyle(.inset)
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "暂无日志" : "没有匹配的日志",
                                           systemImage: "list.bullet.rectangle")
                }
            }
        }
        .alert("清空全部日志？", isPresented: $confirmingClear) {
            Button("取消", role: .cancel) {}
            Button("全部清空", role: .destructive) {
                model.clearLogs()
                query = ""
                copied = nil
            }
        } message: {
            Text("所有分类的本地日志、连接记录和直连失败记录都会被删除，无法撤销。当前网络连接不受影响。")
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }
}
