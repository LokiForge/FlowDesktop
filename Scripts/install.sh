#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -d dist/VeyKite.app || -L dist/VeyKite.app ]]; then
    printf '未找到发布包，请先运行 bash Scripts/build.sh。\n' >&2
    exit 1
fi

target=/Applications/VeyKite.app
work=$(mktemp -d "/Applications/.VeyKite.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/VeyKite.app"
ditto dist/VeyKite.app "$app"
codesign --verify --deep --strict "$app"

check_bundle() {
    local bundle="$1"
    [[ -d "$bundle" && ! -L "$bundle" && ! -L "$bundle/Contents" &&
       ! -L "$bundle/Contents/Info.plist" &&
       $(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist") == cn.astation.mihomo.flow ]] || {
        printf '无法确认 VeyKite 应用身份，已取消安装：%s\n' "$bundle" >&2
        exit 1
    }
}

check_bundle "$app"
action=install
if [[ -e "$target" || -L "$target" ]]; then
    check_bundle "$target"
    action=replace
fi
# Keep the existing app in place until the complete, verified copy is ready.
swift - "$app" "$target" "$action" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
let flags = args[3] == "replace" ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(args[1], args[2], UInt32(flags)) == 0 else {
    perror("VeyKite.app")
    exit(1)
}
SWIFT
printf '已安装 %s\n' "$target"
