import FlowKit
import Foundation

guard CommandLine.arguments.count == 2, ["--import-v2rayn", "--check", "--reload"].contains(CommandLine.arguments[1]), getuid() != 0 else {
    print("swift run FlowImport --import-v2rayn | --check | --reload")
    exit(2)
}
do {
    let root = URL.currentDirectory()
    var old = try Library.read()
    if CommandLine.arguments[1] == "--reload" {
        let library = try old.validated(resources: root.appendingPathComponent("Resources"),
                                        binary: root.appendingPathComponent(".vendor/mihomo"))
        try library.save()
        print("本地订阅已重新载入，共 \(library.nodes.count) 条。")
        exit(0)
    }
    if CommandLine.arguments[1] == "--check" {
        let engine = try Engine(resources: root.appendingPathComponent("Resources"), tun: false,
                                binary: root.appendingPathComponent(".vendor/mihomo"))
        let state = try engine.apply(old.profile)
        let delay = try engine.test(old.testLinks.selected)
        engine.stop()
        let good = state.nodes.filter { (delay[$0] ?? 0) > 0 }
        print("HTTPS 测试成功 \(good.count)/\(state.nodes.count)，当前选择可用 \(good.contains(state.selection))")
        exit(good.isEmpty ? 1 : 0)
    }
    let feeds = try FeedLoader.fromV2RayN()
    let count = try old.addFeeds(feeds)
    try old.save()
    print("已保存 \(count) 个订阅，请在 VeyKite 中手动刷新获取节点。")
} catch {
    print((error as? LocalizedError)?.errorDescription ?? "本机读取或保存失败。")
    exit(1)
}
