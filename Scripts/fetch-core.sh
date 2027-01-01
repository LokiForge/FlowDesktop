#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=v1.19.35
digest=82964a173f0c8741e22cf361dd9b78da1e8840c02ec0a1af6b5aa849a684aed7
mkdir -p .vendor
archive=".vendor/mihomo-$version.gz"
if ! printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 --check --status 2>/dev/null; then
    curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 --max-time 120 \
      "https://github.com/MetaCubeX/mihomo/releases/download/$version/mihomo-darwin-arm64-$version.gz" -o "$archive"
fi
printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 --check
gzip -dc "$archive" > .vendor/mihomo.new
chmod 755 .vendor/mihomo.new
mv .vendor/mihomo.new .vendor/mihomo
.vendor/mihomo -v
