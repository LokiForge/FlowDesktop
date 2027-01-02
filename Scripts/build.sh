#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -m) == arm64 ]] || { echo "此构建支持 Apple Silicon"; exit 1; }
bash Scripts/fetch-core.sh
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --release --locked --target aarch64-apple-darwin
swift build -c release
bin=$(swift build -c release --show-bin-path)
mkdir -p dist .build/VeyKite.iconset
swift Scripts/Icon.swift
work=$(mktemp -d "$PWD/.build/macos.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/VeyKite.app"
res="$app/Contents/Resources"
service="$res/Service"
mkdir -p "$app/Contents/MacOS" "$service"
iconutil -c icns .build/VeyKite.iconset -o "$res/VeyKite.icns"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/Mihomo-LICENSE "$res/Mihomo-LICENSE"
install -m 644 Resources/NOTICE.txt "$res/NOTICE.txt"
install -m 755 "${CARGO_TARGET_DIR:-target}/aarch64-apple-darwin/release/VeyKite" "$app/Contents/MacOS/VeyKite"
install -m 755 "$bin/VeyKiteHost" "$app/Contents/MacOS/VeyKiteHost"
codesign --force --sign - --identifier cn.astation.mihomo.host "$app/Contents/MacOS/VeyKiteHost"
install -m 755 "$bin/FlowService" .vendor/mihomo "$service/"
ditto Resources/rules "$service/rules"
codesign --force --sign - --identifier cn.astation.mihomo.service "$service/FlowService"
codesign --verify "$service/mihomo"
(cd "$service" && /usr/bin/shasum -a 256 FlowService mihomo rules/{cn-domain,cn-ip,private-domain,private-ip}.mrs > SHA256SUMS)
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
# Swap complete bundles only after signing succeeds. The old bundle leaves with the staging directory.
target="$PWD/dist/VeyKite.app"
if [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" && -d "$target" && $(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist") == cn.astation.mihomo.flow ]] || exit 1
    swift - "$app" "$target" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
guard renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) == 0 else {
    perror("VeyKite.app")
    exit(1)
}
SWIFT
else
    mv "$app" "$target"
fi
printf '已构建 %s\n' "$target"
