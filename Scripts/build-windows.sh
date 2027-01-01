#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -x .vendor/dotnet-osx/dotnet ]]; then
    export DOTNET_ROOT="$PWD/.vendor/dotnet-osx"
    export PATH="$DOTNET_ROOT:$PATH"
    export DOTNET_CLI_HOME="$PWD/.vendor/cli"
    export NUGET_PACKAGES="$PWD/.vendor/packages"
fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
command -v dotnet >/dev/null || { echo "需要 .NET 10 SDK"; exit 1; }
bash Scripts/fetch-core-windows.sh
mkdir -p dist .build
work=$(mktemp -d "$PWD/.build/windows.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
name=Flow-Windows-x64
out="$work/$name"
dotnet publish Windows/Flow.csproj -c Release -o "$out" "$@"
python3 - "$out" <<'PY'
import json, shutil, struct, sys
from pathlib import Path
out = Path(sys.argv[1])
assets = json.loads(Path("Windows/obj/project.assets.json").read_text())
deps = next(iter(assets["project"]["frameworks"].values()))["downloadDependencies"]
dest = out / "licenses"
dest.mkdir()
for package, files in {
    "Microsoft.NETCore.App.Runtime.win-x64": ["LICENSE.TXT", "THIRD-PARTY-NOTICES.TXT"],
    "Microsoft.WindowsDesktop.App.Runtime.win-x64": ["LICENSE"]
}.items():
    version = next(p["version"] for p in deps if p["name"] == package).strip("[]").split(",")[0]
    for source in files:
        paths = [Path(root) / package.lower() / version / source for root in assets["packageFolders"]]
        shutil.copyfile(next(path for path in paths if path.exists()), dest / (package + "-" + source))

def package(name):
    rel = next(v["path"] for k,v in assets["libraries"].items() if k.startswith(name + "/"))
    return next(Path(d)/rel for d in assets["packageFolders"] if (Path(d)/rel).is_dir())

webview = package("Microsoft.Web.WebView2")
for name in ["LICENSE.txt", "NOTICE.txt"]:
    shutil.copyfile(webview/name, dest/("WebView2-" + name))
for name in ["System.Diagnostics.EventLog", "System.ServiceProcess.ServiceController"]:
    shutil.copyfile(package(name)/"THIRD-PARTY-NOTICES.TXT", dest/(name + "-NOTICES.txt"))
shutil.copyfile(webview/"runtimes/win-x64/native/WebView2Loader.dll", out/"WebView2Loader.dll")
for xml in out.glob("Microsoft.Web.WebView2.*.xml"):
    xml.unlink()
for exe in ["Flow.exe", "core/mihomo.exe", "WebView2Loader.dll"]:
    data = (out / exe).read_bytes()
    pe = struct.unpack_from("<I", data, 60)[0]
    if data[:2] != b"MZ" or data[pe:pe+6] != b"PE\0\0\x64\x86":
        raise SystemExit("Expected Windows x64 binary: " + exe)
    if exe == "Flow.exe":
        if struct.unpack_from("<H", data, pe+24+68)[0] != 2 or b"asInvoker" not in data:
            raise SystemExit("Missing GUI subsystem or UAC manifest")
        if any(marker not in data for marker in [
            b"System.Windows.Forms.dll", b"System.ServiceProcess.ServiceController.dll",
            b"Microsoft.Web.WebView2.Core.dll", b"Flow.dll", b"flow.js", b"flow.css", b"index.html"
        ]):
            raise SystemExit("Missing application bundle")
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
        [[ "$file" =~ ^Flow-Windows-x64-[0-9]+\.[0-9]+\.[0-9]+(-(preview|alpha|beta|rc)\.[0-9]+)?\.zip(\.sha256)?$ ]] || continue
        unlink "$file"
    done
)
printf '已构建 %s/dist/%s.zip\n' "$PWD" "$name"
