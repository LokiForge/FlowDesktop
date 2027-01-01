import FlowKit
import SwiftUI

struct LinkTests: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: String?
    @State private var pendingRemoval: String?
    @State private var input = ""
    @State private var issue = ""
    @State private var sheet = false

    private var links: TestLinks { model.saved.testLinks }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("测试链接", systemImage: "link").font(.headline)
                Spacer()
                Button("添加链接", systemImage: "plus") { edit(nil) }
                    .buttonStyle(.borderedProminent)
            }
            List(links.items, id: \.self) { url in
                let current = url == links.selected
                HStack(spacing: 16) {
                    Button {
                        do { try model.changeLinks { $0.choose(url) } }
                        catch { model.report(error) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: current ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(current ? Color.accentColor : Color.secondary)
                            Text(url).lineLimit(1).truncationMode(.middle)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(current ? .isSelected : [])
                    .help(url)
                    Button("编辑链接", systemImage: "pencil") { edit(url) }
                        .labelStyle(.iconOnly).help("编辑链接")
                    Button("删除链接", systemImage: "trash") { pendingRemoval = url }
                        .labelStyle(.iconOnly).disabled(links.items.count < 2)
                        .help(links.items.count < 2 ? "至少保留一个链接" : "删除链接")
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 10)
            }
            .listStyle(.inset)
        }
        .disabled(model.busy)
        .sheet(isPresented: $sheet) {
            VStack(alignment: .leading, spacing: 16) {
                Text(editing == nil ? "添加测试链接" : "编辑测试链接").font(.headline)
                TextField("https://example.com", text: $input)
                    .textFieldStyle(.roundedBorder).onSubmit(save)
                if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { sheet = false }.keyboardShortcut(.cancelAction)
                    Button("保存", action: save).keyboardShortcut(.defaultAction)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(22).frame(width: 470)
        }
        .alert("删除测试链接？", isPresented: Binding(get: { pendingRemoval != nil },
               set: { if !$0 { pendingRemoval = nil } }), presenting: pendingRemoval) { url in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do { try model.changeLinks { $0.remove(url) } }
                catch { model.report(error) }
            }
        } message: { url in Text(url) }
    }

    private func edit(_ original: String?) {
        editing = original
        input = original ?? ""
        issue = ""
        sheet = true
    }

    private func save() {
        do {
            try model.changeLinks { try $0.save(input, replacing: editing) }
            sheet = false
        } catch { issue = error.localizedDescription }
    }
}
