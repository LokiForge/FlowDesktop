#!/bin/bash
# Build a drag-to-install image and check the copy that users will mount.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/build.sh
name=Flow-macOS-arm64.dmg
work=$(mktemp -d "$PWD/.build/dmg.XXXXXXXX")
mount="$work/mount"
cleanup() {
    if mount | grep -Fq " on $mount ("; then
        hdiutil detach "$mount" -quiet || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/source" "$mount"
ditto --norsrc --noextattr dist/Flow.app "$work/source/Flow.app"
ln -s /Applications "$work/source/Applications"
hdiutil create -volname Flow -fs HFS+ -format UDZO -srcfolder "$work/source" "$work/$name"
hdiutil verify "$work/$name"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$work/$name"
app="$mount/Flow.app"
test "$(readlink "$mount/Applications")" = /Applications
cmp Resources/Info.plist "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
for binary in MacOS/Flow Resources/Service/{FlowService,mihomo}; do
    test "$(lipo -archs "$app/Contents/$binary")" = arm64
done
(cd "$app/Contents/Resources/Service" && shasum -a 256 -c SHA256SUMS)
hdiutil detach "$mount"
(cd "$work" && shasum -a 256 "$name" > "$name.sha256")
mv "$work/$name" "$work/$name.sha256" dist/
(cd dist && shasum -a 256 -c "$name.sha256")
