#!/bin/bash
# Build a drag-to-install image and check the copy that users will mount.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/build.sh
name=VeyKite-macOS-arm64.dmg
work=$(mktemp -d "$PWD/.build/dmg.XXXXXXXX")
mount="$work/mount"
cleanup() {
    if mount | grep -Fq " on $mount ("; then
        hdiutil detach "$mount" -quiet || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$mount"
python="${PYTHON_BIN:-python3.13}"
if [[ ! -x .vendor/dmg/bin/python ]]; then "$python" -m venv .vendor/dmg; fi
py=.vendor/dmg/bin/python
"$py" -m pip install --disable-pip-version-check --only-binary=:all: --require-hashes -r macOS/tools/dmg-requirements.txt
swift macOS/tools/InstallBackground.swift "$work"
"$py" -m dmgbuild -s macOS/tools/dmg.py -D "app=$PWD/dist/VeyKite.app" -D "background=$work/install.png" VeyKite "$work/$name"
hdiutil verify "$work/$name"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$work/$name"
app="$mount/VeyKite.app"
test "$(readlink "$mount/Applications")" = /Applications
cmp Resources/Info.plist "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
test "$("$app/Contents/MacOS/VeyKiteHost" --identity)" = "cn.astation.mihomo.flow Service"
"$app/Contents/MacOS/VeyKite" --check-offline
test -s "$mount/.background.tiff"
"$py" - "$mount/.DS_Store" <<'CHECK'
from ds_store import DSStore
import sys
with DSStore.open(sys.argv[1],"r") as store:
    assert store["VeyKite.app"]["Iloc"] == (145,173)
    assert store["Applications"]["Iloc"] == (455,173)
CHECK
for binary in MacOS/VeyKite MacOS/VeyKiteHost Resources/Service/{FlowService,mihomo}; do
    test "$(lipo -archs "$app/Contents/$binary")" = arm64
done
(cd "$app/Contents/Resources/Service" && shasum -a 256 -c SHA256SUMS)
hdiutil detach "$mount"
(cd "$work" && shasum -a 256 "$name" > "$name.sha256")
mv "$work/$name" "$work/$name.sha256" dist/
(cd dist && shasum -a 256 -c "$name.sha256")
