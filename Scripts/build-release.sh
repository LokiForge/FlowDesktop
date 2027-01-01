#!/bin/bash
# Prepare both release archives from the same checkout on Apple Silicon.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
grep -Fq "<Version>$version-preview." Windows/Flow.csproj
grep -Fq "version=\"$version.0\"" Windows/app.manifest
if [[ -x .vendor/dotnet-osx/dotnet ]]; then
    export DOTNET_ROOT="$PWD/.vendor/dotnet-osx"
    export PATH="$DOTNET_ROOT:$PATH"
    export DOTNET_CLI_HOME="$PWD/.vendor/cli"
    export NUGET_PACKAGES="$PWD/.vendor/packages"
fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
bash Scripts/fetch-core.sh
swift test
dotnet run --project Windows/Tests -- .vendor/mihomo Resources/rules
python3 Windows/Tests/preview.py
bash Scripts/package-macos.sh
bash Scripts/build-windows.sh
(cd dist && shasum -a 256 -c Flow-macOS-arm64.dmg.sha256 Flow-Windows-x64.zip.sha256)
printf 'Flow v%s · dist/\n' "$version"
