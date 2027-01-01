#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=v1.19.35
# https://github.com/MetaCubeX/mihomo/releases/expanded_assets/v1.19.35
digest=ef7dd4dfd66a3c0f89325b6a69a946ca0962f5419c2e35df70d64647cde5dc6a
name=mihomo-windows-amd64-compatible
directory=.vendor/windows-amd64
archive="$directory/$name-$version.zip"
mkdir -p "$directory"
temporary=$(mktemp -d "$directory/fetch.XXXXXXXX")
trap 'rm -rf "$temporary"' EXIT

check_archive() {
    printf '%s  %s\n' "$digest" "$1" | shasum -a 256 --check --status
}
if ! check_archive "$archive" 2>/dev/null; then
    curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 --max-time 180 \
        "https://github.com/MetaCubeX/mihomo/releases/download/$version/$name-$version.zip" \
        -o "$temporary/core.zip"
    check_archive "$temporary/core.zip" || { echo "Windows 内核压缩包 SHA-256 校验失败" >&2; exit 1; }
    mv "$temporary/core.zip" "$archive"
fi
unzip -p "$archive" "$name.exe" > "$temporary/mihomo.exe"
mv "$temporary/mihomo.exe" "$directory/mihomo.exe"
shasum -a 256 "$directory/mihomo.exe"
