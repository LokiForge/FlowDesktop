import FlowKit
import SwiftUI

struct Dashboard: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    @State private var byLatency = false
    @State private var adding = false
    @State private var removing: ManualNode?

    private var nodes: [String] {
        let matches = model.saved.nodes.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        guard byLatency else { return matches }
        func rank(_ name: String) -> Int {
            guard let delay = model.delays[name], delay > 0 else { return .max }
            return delay
        }
        return matches.sorted { rank($0) < rank($1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(model.tunnelStatus, systemImage: model.connected ? "checkmark.circle.fill" : "circle")
                        .font(.headline).foregroundStyle(model.connected ? Color.green : Color.primary)
                    Text(model.saved.selection ?? "未选择节点")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Label("当前规则", systemImage: "list.bullet").foregroundStyle(.secondary).font(.caption)
                    Text(model.saved.activePage.name)
                        .lineLimit(1).truncationMode(.middle).help(model.saved.activePage.name)
                }
                .frame(width: 160, alignment: .leading)
                speed(model.download, label: "下载", symbol: "arrow.down")
                speed(model.upload, label: "上传", symbol: "arrow.up")
            }
            if model.systemProxy {
                Label("系统代理仍在运行，部分流量可能继续使用原代理。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider()
            if model.saved.nodes.isEmpty {
                ContentUnavailableView {
                    Label("暂无节点", systemImage: "network")
                } actions: {
                    Button("管理订阅", systemImage: "link") { model.page = .feeds }
                    addButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                nodeList
            }
        }
        .sheet(isPresented: $adding) { LinkSheet(kind: .node) }
        .onChange(of: model.saved.manualNodes.count) { old, new in
            if new > old { query = "" }
        }
        .alert("移除手动添加的节点？", isPresented: Binding(get: { removing != nil },
               set: { if !$0 { removing = nil } }), presenting: removing) { node in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { model.removeNode(node.id) }
        } message: { node in
            Text(node.name)
        }
    }

    private var addButton: some View {
        Button("添加节点", systemImage: "plus") { adding = true }
            .buttonStyle(.borderedProminent).disabled(model.busy)
    }

    private func speed(_ bytes: Int64, label: String, symbol: String) -> some View {
        let rate = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return VStack(alignment: .leading, spacing: 3) {
            Label(label, systemImage: symbol).foregroundStyle(.secondary).font(.caption)
            Text(bytes > 0 ? "\(rate)/s" : "0 B/s").monospacedDigit().lineLimit(1)
        }
        .frame(width: 82, alignment: .leading)
    }

    private var nodeList: some View {
        let visible = nodes
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                SearchField(placeholder: "搜索节点", query: $query)
                Button {
                    model.page = .probe
                } label: {
                    Label(URL(string: model.saved.testLinks.selected)?.host ?? "测试链接", systemImage: "link")
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 110)
                }
                .buttonStyle(.borderless).help(model.saved.testLinks.selected)
                Toggle("按延迟排序", isOn: $byLatency).toggleStyle(.checkbox)
                Button("测试延迟", systemImage: "gauge.with.dots.needle.50percent") { model.test() }
                    .help("测试全部节点的延迟").disabled(model.busy)
                addButton
            }
            List(visible, id: \.self) { name in
                let selected = model.saved.selection == name
                let manual = model.saved.manualNodes.first { $0.name == name }
                HStack(spacing: 12) {
                    Button {
                        if !selected { model.select(name) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            Text(name).lineLimit(1).truncationMode(.middle)
                            if manual != nil { Text("手动").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            if let delay = model.delays[name] {
                                Text(delay > 0 ? "\(delay) ms" : "超时")
                                    .monospacedDigit().foregroundStyle(delay > 0 ? Color.primary : Color.orange)
                            } else {
                                Text("未测试").foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(name)
                    if let manual {
                        Button("移除节点", systemImage: "trash") { removing = manual }
                            .buttonStyle(.borderless).labelStyle(.iconOnly).help("移除节点")
                    }
                }
                .disabled(model.busy)
            }
            .listStyle(.inset)
            .overlay {
                if visible.isEmpty { Text("没有匹配的节点").foregroundStyle(.secondary) }
            }
        }
    }
}

private struct SearchField: View {
    let placeholder: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $query)
                .textFieldStyle(.roundedBorder)
            if !query.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(.secondary).help("清除搜索")
            }
        }
    }
}
