import CryptoKit
import Foundation
import FlowKit
import Security

enum Installer {
    private static let label = "cn.astation.mihomo"
    private static let home = "/Library/PrivilegedHelperTools/\(label)"
    private static let plist = "/Library/LaunchDaemons/\(label).plist"
    private static let files = [
        "FlowService", "mihomo", "rules/cn-domain.mrs", "rules/cn-ip.mrs",
        "rules/private-domain.mrs", "rules/private-ip.mrs"
    ]

    private enum Failure: LocalizedError {
        case invalidBundle, cancelled, install, uninstall

        var errorDescription: String? {
            switch self {
            case .invalidBundle: return "后台服务文件校验失败，请重新构建或安装应用。"
            case .cancelled: return "已取消管理员授权。"
            case .install: return "无法安装后台服务，请检查管理员权限和系统的后台项目设置。"
            case .uninstall: return "无法卸载后台服务，请检查管理员权限。"
            }
        }
    }

    private static func propertyList() throws -> Data {
        let values: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["\(home)/FlowService", String(getuid())],
            "RunAtLoad": true,
            "KeepAlive": true,
            "Umask": 0o077
        ]
        return try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    private static var resources: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Service", isDirectory: true)
    }

    static var present: Bool { FileManager.default.fileExists(atPath: plist) }

    static var installed: Bool {
        guard let resources,
              let expected = try? Data(contentsOf: resources.appendingPathComponent("SHA256SUMS")),
              let stamp = try? Data(contentsOf: URL(fileURLWithPath: home + "/SHA256SUMS")),
              stamp == expected,
              let current = try? Data(contentsOf: URL(fileURLWithPath: plist)),
              let desired = try? propertyList(), current == desired else { return false }
        return files.allSatisfy { FileManager.default.fileExists(atPath: home + "/" + $0) }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkedManifest(_ source: URL) throws -> (Data, [String: String]) {
        let manifest = try Data(contentsOf: source.appendingPathComponent("SHA256SUMS"))
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard getuid() >= 501, getuid() != uid_t.max,
              SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, flags, &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              try Data(contentsOf: source.appendingPathComponent("SHA256SUMS")) == manifest
        else { throw Failure.invalidBundle }

        var hashes = [String: String]()
        for name in files {
            let path = source.appendingPathComponent(name)
            let attrs = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else { throw Failure.invalidBundle }
            hashes[name] = digest(try Data(contentsOf: path))
        }
        let lines = files.map { "\(hashes[$0]!)  \($0)\n" }.joined()
        guard Data(lines.utf8) == manifest else { throw Failure.invalidBundle }
        return (manifest, hashes)
    }

    // Pass the shell text as data to a fixed AppleScript, never as AppleScript source.
    private static func authorize(_ script: String, removing: Bool) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", """
            on run args
                try
                    do shell script (item 1 of args) with administrator privileges with prompt (item 2 of args)
                on error number -128
                    return "cancelled"
                end try
            end run
            """, script, removing ? "VeyKite 需要卸载 TUN 后台服务。" : "VeyKite 需要安装 TUN 后台服务。"]
        let result = Pipe()
        task.standardOutput = result
        task.standardError = result
        try task.run()
        let output = result.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        if String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "cancelled" {
            throw Failure.cancelled
        }
        guard task.terminationStatus == 0 else {
            if CommandLine.arguments.contains("--upgrade-service") {
                print(String(decoding: output.prefix(600), as: UTF8.self))
            }
            throw removing ? Failure.uninstall : Failure.install
        }
    }

    private static let preamble = """
        set -eu
        umask 077
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        base=/Library/PrivilegedHelperTools
        home=\(home)
        plist=\(plist)
        job=system/\(label)
        trusted_dir() {
            [ ! -L "$1" ] && [ -d "$1" ] && [ "$(/usr/bin/stat -f %u "$1")" = 0 ] &&
            [ $((0$(/usr/bin/stat -f %Lp "$1") & 022)) -eq 0 ]
        }
        trusted_dir /Library
        trusted_dir /Library/LaunchDaemons
        [ ! -L "$base" ] && [ ! -L "$home" ] && [ ! -L "$plist" ] || exit 1
        if [ -e "$base" ]; then trusted_dir "$base"; fi
        if [ -e "$home" ]; then
            trusted_dir "$home"
            [ -f "$home/SHA256SUMS" ] && [ ! -L "$home/SHA256SUMS" ] || exit 1
        fi
        if [ -e "$plist" ]; then
            [ -f "$plist" ] && [ "$(/usr/bin/stat -f %u "$plist")" = 0 ] || exit 1
            [ "$(/usr/bin/plutil -extract ProgramArguments.0 raw "$plist")" = "$home/FlowService" ] || exit 1
        fi
        stop_service() {
            if /bin/launchctl print "$job" >/dev/null 2>&1; then
                /bin/launchctl bootout "$job"
                for n in {1..50}; do
                    /bin/launchctl print "$job" >/dev/null 2>&1 || break
                    /bin/sleep 0.1
                done
            fi
        }
        start_service() {
            for n in 1 2 3 4 5; do
                /bin/launchctl bootstrap system "$plist" && return 0
                /bin/sleep 1
            done
            return 1
        }

        """

    // Validate the saved profile while the old service is still handling traffic.
    static func upgradeRunningService() throws {
        guard let resources, getuid() != 0 else { throw Failure.invalidBundle }
        let old = try? Command.status.call()
        let library = try Library.read()
        guard old?.connected != true || old?.selection == library.selection, !library.nodes.isEmpty else {
            throw FlowError("运行中的节点与配置不一致，请先检查连接。")
        }
        let verified = try library.validated(resources: resources)
        guard verified.selection == library.selection, verified.nodes == library.nodes else {
            throw FlowError("新版内核的节点列表有变化，已保留旧服务。")
        }
        if !installed || old == nil { try install() }
        guard installed else { throw Failure.install }
        for _ in 0..<100 {
            if (try? Command.status.call()) != nil {
                let state = try Command.start(Library.read().profile).call()
                guard state.connected, state.selection == library.selection else {
                    throw FlowError("服务已更新，请检查节点和连接。")
                }
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw FlowError("新服务尚未响应。")
    }

    static func install() throws {
        guard let resources, let (manifest, hashes) = try? checkedManifest(resources) else {
            throw Failure.invalidBundle
        }
        let property = try propertyList()
        let source = resources.path.replacingOccurrences(of: "'", with: "'\\''")
        let copies = files.map { "stage_file '\($0)' \(hashes[$0]!)" }.joined(separator: "\n")
        try authorize(preamble + """
            src='\(source)'
            if [ ! -d "$base" ]; then /bin/mkdir -m 755 "$base"; fi
            trusted_dir "$base"
            stage=$(/usr/bin/mktemp -d "$base/.\(label).XXXXXXXX")
            trap '/bin/rm -rf "$stage"' EXIT
            new="$stage/new"
            /bin/mkdir -p "$new/rules"
            [ ! -L "$src" ] && [ ! -L "$src/rules" ] || exit 1
            stage_file() {
                [ ! -L "$src/$1" ] && [ -f "$src/$1" ] || exit 1
                /bin/cat "$src/$1" > "$new/$1"
                hash=$(/usr/bin/openssl dgst -sha256 -r "$new/$1")
                [ "${hash%% *}" = "$2" ] || exit 1
            }
            \(copies)
            /bin/echo '\(manifest.base64EncodedString())' | /usr/bin/base64 -D > "$new/SHA256SUMS"
            /bin/echo '\(property.base64EncodedString())' | /usr/bin/base64 -D > "$stage/service.plist"
            /usr/bin/plutil -lint "$stage/service.plist" >/dev/null
            /bin/chmod 755 "$new" "$new/rules" "$new/FlowService" "$new/mihomo"
            /bin/chmod 644 "$new/SHA256SUMS" "$new"/rules/*.mrs "$stage/service.plist"
            stop_service
            rollback() {
                set +e
                if [ ! -d "$new" ]; then /bin/mv "$home" "$new"; fi
                if [ ! -f "$stage/service.plist" ]; then /bin/mv "$plist" "$stage/service.plist"; fi
                if [ -d "$stage/previous" ]; then /bin/mv "$stage/previous" "$home"; fi
                if [ -f "$stage/previous.plist" ]; then /bin/mv "$stage/previous.plist" "$plist"; fi
                if [ -f "$plist" ]; then start_service; fi
            }
            trap 'rollback; /bin/rm -rf "$stage"; exit 1' EXIT
            if [ -d "$home" ]; then /bin/mv "$home" "$stage/previous"; fi
            if [ -f "$plist" ]; then /bin/mv "$plist" "$stage/previous.plist"; fi
            /bin/mv "$new" "$home"
            /bin/mv "$stage/service.plist" "$plist"
            start_service
            trap '/bin/rm -rf "$stage"' EXIT
            """, removing: false)
    }

    static func uninstall() throws {
        try authorize(preamble + """
            stop_service
            /bin/rm -f "$plist"
            /bin/rm -rf "$home"
            if [ -S /var/run/\(label).sock ]; then /bin/rm -f /var/run/\(label).sock; fi
            """, removing: true)
    }
}
