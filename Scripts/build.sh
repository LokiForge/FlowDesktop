#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -m) == arm64 ]] || { echo "此构建支持 Apple Silicon"; exit 1; }
bash Scripts/fetch-core.sh
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --release --locked --target aarch64-apple-darwin
swift build -c release
bin=$(swift build -c release --show-bin-path)
mkdir -p dist .build/Flow.iconset
swift Scripts/Icon.swift
work=$(mktemp -d "$PWD/.build/macos.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Flow.app"
res="$app/Contents/Resources"
service="$res/Service"
mkdir -p "$app/Contents/MacOS" "$service"
iconutil -c icns .build/Flow.iconset -o "$res/Flow.icns"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/Mihomo-LICENSE "$res/Mihomo-LICENSE"
install -m 644 Resources/NOTICE.txt "$res/NOTICE.txt"
install -m 755 "${CARGO_TARGET_DIR:-target}/aarch64-apple-darwin/release/Flow" "$app/Contents/MacOS/Flow"
install -m 755 "$bin/FlowHost" "$app/Contents/MacOS/FlowHost"
codesign --force --sign - --identifier cn.astation.mihomo.host "$app/Contents/MacOS/FlowHost"
install -m 755 "$bin/FlowService" .vendor/mihomo "$service/"
ditto Resources/rules "$service/rules"
codesign --force --sign - --identifier cn.astation.mihomo.service "$service/FlowService"
codesign --verify "$service/mihomo"
(cd "$service" && /usr/bin/shasum -a 256 FlowService mihomo rules/{cn-domain,cn-ip,private-domain,private-ip}.mrs > SHA256SUMS)
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
# Swap complete bundles only after signing succeeds. The old bundle leaves with the staging directory.
target="$PWD/dist/Flow.app"
if [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" && -d "$target" && $(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist") == cn.astation.mihomo.flow ]] || exit 1
    swift - "$app" "$target" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
guard renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) == 0 else {
    perror("Flow.app")
    exit(1)
}
SWIFT
else
    mv "$app" "$target"
fi
printf '已构建 %s\n' "$target"
