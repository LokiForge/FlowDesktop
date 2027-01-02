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
python3 Scripts/check-restart.py
bash Scripts/build-windows.sh
# Verify real packages on disposable copies without running an installed client.
VEYKITE_TEST_MAC_PACKAGE="$PWD/dist/VeyKite-macOS-arm64.dmg" \
    cargo test --release --locked update::installer::macos::tests::verify_apple_update_transaction -- --ignored --exact
VEYKITE_TEST_WINDOWS_PACKAGE="$PWD/dist/VeyKite-Windows-x64.zip" \
    cargo test --release --locked update::installer::archive::tests::real_zip -- --ignored --exact
(cd dist && shasum -a 256 VeyKite-macOS-arm64.dmg VeyKite-Windows-x64.zip)
printf 'VeyKite v%s · dist/\n' "$version"
