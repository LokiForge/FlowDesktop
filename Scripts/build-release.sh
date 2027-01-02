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
bash Scripts/build-windows.sh
(cd dist && shasum -a 256 -c Flow-macOS-arm64.dmg.sha256 Flow-Windows-x64.zip.sha256)
printf 'Flow v%s · dist/\n' "$version"
