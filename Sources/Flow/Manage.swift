import FlowKit
import SwiftUI

struct SubscriptionsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var adding = false
    @State private var editing: Feed?
    @State private var removing: UUID?

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Picker("自动刷新", selection: Binding(get: { model.saved.hours }, set: { model.interval($0) })) {
                    Text("关闭").tag(0)
                    ForEach([1, 6, 12, 24], id: \.self) { Text("每 \($0) 小时").tag($0) }
                }
                .fixedSize()
                .help("新增订阅或更改链接、User-Agent 后，需先手动刷新成功")
                Spacer()
                Button("全部刷新", systemImage: "arrow.clockwise") { model.update() }
                    .disabled(model.saved.entries.isEmpty)
                Button("从 v2rayN 导入", systemImage: "square.and.arrow.down") { model.importV2RayN() }
                    .help("导入 v2rayN 中已启用的 HTTPS 订阅")
                Button("添加订阅", systemImage: "plus") { adding = true }
                    .buttonStyle(.borderedProminent)
            }
            List(model.saved.entries, id: \.id) { entry in
                HStack(spacing: 14) {
                    Image(systemName: "link").font(.title3).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.feed.name).fontWeight(.medium).lineLimit(1)
                        if entry.needsManualRefresh {
                            Text(entry.pending ? "待手动刷新" : "待手动刷新 · 保留原有 \(entry.count) 个节点")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if let updated = entry.updated {
                            Text("\(entry.count) 个节点 · 更新于 \(updated.formatted(.dateTime.month().day().hour().minute()))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("刷新", systemImage: "arrow.clockwise") { model.update(entry.id) }
                        .help("刷新此订阅")
                    Button("编辑", systemImage: "pencil") { editing = entry.feed }
                        .help("编辑此订阅")
                    Button("移除", systemImage: "trash") { removing = entry.id }
                        .labelStyle(.iconOnly).help("移除此订阅")
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 9)
            }
            .listStyle(.inset)
            .overlay {
                if model.saved.entries.isEmpty {
                    ContentUnavailableView("暂无订阅", systemImage: "link")
                }
            }
        }
        .disabled(model.busy)
        .sheet(isPresented: $adding) { LinkSheet(kind: .feed(nil)) }
        .sheet(item: $editing) { feed in LinkSheet(kind: .feed(feed)) }
        .alert("移除订阅？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { id in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { model.remove(id) }
        } message: { _ in
            Text("将同时移除此订阅下的节点，保留自定义分流规则。")
        }
    }
}

struct LinkSheet: View {
    enum Kind { case feed(Feed?), node }
    let kind: Kind
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var link = ""
    @State private var agent = ""
    @State private var showLink = false
    @State private var errorText = ""
    @State private var submitted = false

    init(kind: Kind) {
        self.kind = kind
        if case let .feed(feed?) = kind {
            _name = State(initialValue: feed.name)
            _link = State(initialValue: feed.link)
            _agent = State(initialValue: feed.agent)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch kind {
            case .feed(let feed):
                Text(feed == nil ? "添加订阅" : "编辑订阅").font(.headline)
                feedFields
                Text(feed == nil ? "保存后请手动刷新，首次刷新时才会检查链接并获取节点。"
                                 : "更改链接或 User-Agent 后请手动刷新。刷新成功前，原节点仍可使用。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .node:
                Text("添加节点").font(.headline)
                SecureField("单个节点分享链接", text: $link)
                TextField("节点名称（可选）", text: $name)
                Text("支持 VLESS、VMess、SS、Trojan、Hysteria2、TUIC 等分享链接。名称留空时沿用原名。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !errorText.isEmpty {
                Text(errorText).foregroundStyle(.red).font(.callout)
            } else if submitted && model.failed {
                Text(model.message).foregroundStyle(.red).font(.callout)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: save) {
                    if case .node = kind { Text("添加") } else { Text("保存") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(model.busy)
        .interactiveDismissDisabled(model.busy)
        .padding(22).frame(width: 410)
    }

    private var feedFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                Text("订阅链接")
                HStack {
                    if showLink {
                        TextField("HTTPS 订阅链接", text: $link).autocorrectionDisabled()
                    } else {
                        SecureField("HTTPS 订阅链接", text: $link)
                    }
                    Button(showLink ? "隐藏链接" : "显示链接", systemImage: showLink ? "eye.slash" : "eye") {
                        showLink.toggle()
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(showLink ? "隐藏链接" : "显示链接")
                }
            }
            GridRow {
                Text("订阅名称")
                TextField("可选，默认使用域名", text: $name)
            }
            GridRow {
                Text("User-Agent")
                TextField("可选，默认为 mihomo", text: $agent).autocorrectionDisabled()
            }
        }
    }

    private func save() {
        errorText = ""
        do {
            switch kind {
            case .feed(let feed):
                if let feed {
                    try model.editFeed(feed.id, name: name, link: link, agent: agent)
                } else {
                    try model.addFeeds([Feed(name: name, link: link, agent: agent)])
                }
                dismiss()
            case .node:
                let node = try ManualNode(link: link, name: name)
                submitted = true
                model.addNode(node) { dismiss() }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct RulesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var viewed: String?
    @State private var draft = ""
    @State private var naming = false
    @State private var copying = false
    @State private var deleting = false
    @State private var input = ""
    @State private var decision = Decision.proxy
    @State private var removing: RoutingRule?

    private var page: RulePage {
        model.saved.rulePages.first { $0.id == viewed } ?? model.saved.activePage
    }

    private var active: Bool { page.id == model.saved.activePage.id }
    private var editable: Bool { !page.isBuiltin || page.mode == .bypass }

    var body: some View {
        VStack(spacing: 12) {
            tabs
            HStack(spacing: 10) {
                Text("默认策略 · \(page.mode.rawValue)").foregroundStyle(.secondary)
                Spacer()
                if !page.isBuiltin {
                    Button("重命名", systemImage: "pencil") { editName(copy: false) }
                        .labelStyle(.iconOnly).help("重命名")
                    Button("删除方案", systemImage: "trash") { deleting = true }
                        .labelStyle(.iconOnly).disabled(active)
                        .help(active ? "切换到其他方案后可删除" : "删除方案")
                }
                if editable {
                    Button("复制", systemImage: "doc.on.doc") { editName(copy: true) }
                }
                if active {
                    Label("已启用", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("启用", systemImage: "checkmark.circle") { model.activatePage(page.id) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .frame(height: 26)
            if editable {
                editor
            } else {
                ContentUnavailableView {
                    Label("内置方案 · 只读", systemImage: "lock")
                } actions: {
                    Button("复制并编辑", systemImage: "doc.on.doc") { editName(copy: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .disabled(model.busy)
        .onAppear { viewed = model.saved.activePage.id }
        .onChange(of: viewed) { input = "" }
        .alert(copying ? "复制方案" : "重命名方案", isPresented: $naming) {
            TextField("方案名称", text: $draft)
            Button("取消", role: .cancel) {}
            Button(copying ? "复制" : "保存") {
                do {
                    if copying {
                        viewed = try model.duplicatePage(page.id, name: draft)
                    } else {
                        try model.renamePage(page.id, name: draft)
                    }
                } catch { model.report(error) }
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除「\(page.name)」？", isPresented: $deleting) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do {
                    try model.deletePage(page.id)
                    viewed = model.saved.activePage.id
                } catch { model.report(error) }
            }
        } message: {
            Text("此方案的所有自定义规则也会删除。")
        }
        .alert("移除规则？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { rule in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                model.setRule(rule, pageID: page.id, remove: true)
            }
        } message: { rule in
            Text(rule.value)
        }
    }

    private var tabs: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(model.saved.rulePages) { item in
                            let selected = item.id == page.id
                            let enabled = item.id == model.saved.activePage.id
                            Button {
                                viewed = item.id
                            } label: {
                                HStack(spacing: 5) {
                                    if enabled { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                                    Text(item.name).lineLimit(1).frame(maxWidth: 150)
                                }
                                .padding(.horizontal, 10).frame(height: 28)
                                .background(selected ? Color.accentColor.opacity(0.17) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).id(item.id)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .help(enabled ? "\(item.name)（已启用）" : item.name)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: viewed, initial: true) { proxy.scrollTo(page.id, anchor: .center) }
            }
            Menu {
                ForEach(model.saved.rulePages) { item in
                    Button(item.name) { viewed = item.id }
                }
            } label: {
                Label("所有方案", systemImage: "chevron.down")
            }
            .menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize().help("所有方案")
        }
        .frame(height: 30)
    }

    private func editName(copy: Bool) {
        copying = copy
        draft = page.name
        if copy {
            let names = Set(model.saved.rulePages.map(\.name))
            draft = "\(page.name) 副本"
            var index = 2
            while names.contains(draft) {
                draft = "\(page.name) 副本 \(index)"
                index += 1
            }
        }
        naming = true
    }

    @ViewBuilder private var editor: some View {
        HStack(spacing: 10) {
            TextField("域名、IP 或 CIDR 网段", text: $input)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            Picker("分流方式", selection: $decision) {
                Text("代理").tag(Decision.proxy)
                Text("直连").tag(Decision.direct)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 134)
            Button("添加", systemImage: "plus", action: add)
                .buttonStyle(.borderedProminent)
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        HStack(spacing: 14) {
            column(.proxy)
            Divider()
            column(.direct)
        }
    }

    private func column(_ kind: Decision) -> some View {
        let rules = page.rules.filter { $0.decision == kind }
        let proxy = kind == .proxy
        let move = proxy ? "改为直连" : "改为代理"
        let timing = !active ? "启用此方案后生效" : model.connected ? "立即应用，并关闭受影响的旧连接" : "连接时生效"
        return VStack(spacing: 8) {
            HStack {
                Label(proxy ? "强制代理" : "强制直连", systemImage: proxy ? "network" : "arrow.up.right")
                    .font(.headline)
                    .help("域名规则包含子域名，更具体的域名或网段优先。")
                Spacer()
                Text("\(rules.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            List(rules) { rule in
                HStack(spacing: 10) {
                    Text(rule.value).lineLimit(1).truncationMode(.middle).help(rule.value)
                    Spacer(minLength: 0)
                    Button {
                        save(rule.value, as: proxy ? .direct : .proxy)
                    } label: {
                        Image(systemName: proxy ? "arrow.right" : "arrow.left")
                            .frame(width: 24, height: 20)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("\(rule.value) \(move)")
                    .help("\(move)，\(timing)")
                    Button("移除规则", systemImage: "trash") { removing = rule }
                        .help("移除规则")
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
                .padding(.vertical, 5)
            }
            .listStyle(.inset)
            .overlay {
                if rules.isEmpty { Text("暂无规则").foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func add() {
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if save(input, as: decision) { input = "" }
    }

    @discardableResult
    private func save(_ value: String, as decision: Decision) -> Bool {
        do {
            let rule = try RoutingRule(value, decision: decision)
            if !page.rules.contains(rule) {
                model.setRule(rule, pageID: page.id)
            }
            return true
        } catch {
            model.report(error)
            return false
        }
    }
}
