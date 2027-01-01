import AppKit
import FlowKit
import SwiftUI

struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Flow", systemImage: "waveform.path").font(.title2.weight(.semibold)).fixedSize()
                Spacer(minLength: 0)
                Picker("页面", selection: $model.page) {
                    ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 412)
                Spacer(minLength: 0)
                Menu {
                    Toggle("登录时启动", isOn: Binding(get: { model.login }, set: model.setLogin))
                        .disabled(model.busy)
                    if model.installed {
                        Button("卸载 TUN 服务…", role: .destructive) { model.confirmUninstall = true }
                            .disabled(model.busy)
                    } else {
                        Button("安装 TUN 服务…") { model.confirmInstall = true }
                            .disabled(model.busy || model.saved.nodes.isEmpty)
                    }
                    Divider()
                    Button("退出 Flow") { NSApplication.shared.terminate(nil) }
                } label: { Image(systemName: "gearshape") }
                .menuStyle(.borderlessButton).fixedSize().help("设置")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            Group {
                switch model.page {
                case .home: Dashboard()
                case .feeds: SubscriptionsView()
                case .rules: RulesView()
                case .probe: LinkTests()
                case .logs: LogView()
                }
            }
            .frame(width: 620, height: 420, alignment: .topLeading)
            .padding(20)
            Divider()
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: model.failed ? "exclamationmark.circle" : "circle.fill")
                        .font(model.failed ? .body : .system(size: 8))
                        .foregroundStyle(model.failed ? .orange : model.connected ? .green : Color.secondary)
                }
                Text(model.message).lineLimit(1).help(model.message)
                Spacer()
                Text("\(model.saved.activePage.name) · \(model.saved.nodes.count) 个节点")
                    .lineLimit(1).help(model.saved.activePage.name)
            }
            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 36)
        }
        .frame(width: 660)
        .alert("安装 TUN 服务并连接？", isPresented: $model.confirmInstall) {
            Button("稍后", role: .cancel) {}
            Button("安装并连接") { model.connect(install: true) }
        } message: {
            Text(model.systemProxy
                 ? "安装需要管理员授权，完成后每次启动 Flow 都会自动连接。当前系统代理仍在运行，建议先在原客户端关闭系统代理。"
                 : "首次安装需要管理员授权。安装后每次启动 Flow 都会自动连接，退出时断开。")
        }
        .alert("卸载 TUN 服务？", isPresented: $model.confirmUninstall) {
            Button("取消", role: .cancel) {}
            Button("卸载", role: .destructive) { model.uninstall() }
        } message: { Text("当前连接将断开，并关闭登录启动。保留订阅和规则。") }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var panel: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        model.start()
        if !model.login || !model.installed || model.saved.nodes.isEmpty { show() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    func show() {
        if panel == nil {
            let controller = NSHostingController(rootView: MainView().environmentObject(model))
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.title = "Flow"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
    }
    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
}

@main
enum FlowMain {
    @MainActor static func main() {
        guard CommandLine.arguments.dropFirst().first == "--upgrade-service" else {
            FlowApp.main()
            return
        }
        do {
            try Installer.upgradeRunningService()
            print("新版服务已恢复 TUN，节点选择与本地配置一致。")
        } catch {
            print((error as? LocalizedError)?.errorDescription ?? "服务升级未完成。")
            exit(1)
        }
    }
}

struct FlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        MenuBarExtra {
            Tray(model: delegate.model, show: delegate.show)
        } label: {
            TrayIcon(model: delegate.model)
        }
    }
}

struct TrayIcon: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Label("Flow", systemImage: model.connected ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg.rectangle")
    }
}

struct Tray: View {
    @ObservedObject var model: AppModel
    let show: () -> Void
    var body: some View {
        Button("打开 Flow", action: show).keyboardShortcut("o")
        Button("刷新订阅") { model.update() }.disabled(model.busy || model.saved.entries.isEmpty)
        Divider()
        Text(model.tunnelStatus)
        Text(model.saved.selection ?? "未选择节点")
        Text("当前规则 · \(model.saved.activePage.name)")
        Divider()
        Button("退出 Flow") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
