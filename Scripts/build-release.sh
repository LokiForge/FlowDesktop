#!/bin/bash
# Prepare both release archives from the same checkout on Apple Silicon.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
grep -Fq "version = \"$version\"" Cargo.toml
grep -Fq "version=\"$version.0\"" Windows/app.manifest
bash Scripts/fetch-core.sh
cargo test --release --locked
FLOW_BENCH=1 swift test
bash Scripts/package-macos.sh
python3 Scripts/check-proxy.py
bash Scripts/build-windows.sh
(cd dist && shasum -a 256 VeyKite-macOS-arm64.dmg VeyKite-Windows-x64.zip)
printf 'VeyKite v%s · dist/\n' "$version"
