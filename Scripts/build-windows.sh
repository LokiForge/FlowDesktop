#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
cargo build --release --locked --target x86_64-pc-windows-gnu
bash Scripts/fetch-core-windows.sh
mkdir -p dist .build
work=$(mktemp -d "$PWD/.build/windows.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
name=VeyKite-Windows-x64
out="$work/$name"
mkdir -p "$out/core/rules"
cp "${CARGO_TARGET_DIR:-target}/x86_64-pc-windows-gnu/release/VeyKite.exe" "$out/"
cp .vendor/windows-amd64/mihomo.exe Resources/{NOTICE.txt,Mihomo-LICENSE} "$out/core/"
cp Resources/rules/{*.mrs,LICENSE,NOTICE.txt} "$out/core/rules/"
cp Windows/README.txt "$out/"
x86_64-w64-mingw32-objdump -p "$out/VeyKite.exe" > "$work/pe.txt"
if grep -Ei 'DLL Name:.*(webview|coreclr|mscoree|libgcc|libwinpthread|libstdc)' "$work/pe.txt"; then exit 1; fi
python3 - "$out" <<'PY'
import struct, sys
from pathlib import Path
out=Path(sys.argv[1])
for exe in ["VeyKite.exe","core/mihomo.exe"]:
    data = (out / exe).read_bytes()
    pe = struct.unpack_from("<I", data, 60)[0]
    if data[:2] != b"MZ" or data[pe:pe+6] != b"PE\0\0\x64\x86":
        raise SystemExit("Expected Windows x64 binary: " + exe)
    if exe == "VeyKite.exe":
        if struct.unpack_from("<H", data, pe+24+68)[0] != 2 or b"asInvoker" not in data:
            raise SystemExit("Missing GUI subsystem or UAC manifest")
for file in ["cn-domain", "cn-ip", "private-domain", "private-ip"]:
    path = Path(file + ".mrs")
    if (out / "core/rules" / path).read_bytes() != (Path("Resources/rules") / path).read_bytes():
        raise SystemExit("Rule file mismatch: " + str(path))
PY
cmp .vendor/windows-amd64/mihomo.exe "$out/core/mihomo.exe"
(
    cd "$work"
    COPYFILE_DISABLE=1 zip -q -X -r "$name.zip" "$name"
    unzip -tq "$name.zip"
    shasum -a 256 "$name.zip" > "$name.zip.sha256"
    shasum -a 256 -c "$name.zip.sha256"
)
mv "$work/$name.zip" "$work/$name.zip.sha256" dist/
# Keep one stable download path. Only retire legacy release names after verification.
(
    cd dist
    shasum -a 256 -c "$name.zip.sha256"
    for file in "$name"-*.zip "$name"-*.zip.sha256; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        [[ "$file" =~ ^VeyKite-Windows-x64-[0-9]+\.[0-9]+\.[0-9]+(-(preview|alpha|beta|rc)\.[0-9]+)?\.zip(\.sha256)?$ ]] || continue
        unlink "$file"
    done
)
printf '已构建 %s/dist/%s.zip\n' "$PWD" "$name"
