"""Check the new process reports the expected version and waits for the UI lock."""
import fcntl
import os
from pathlib import Path
import plistlib
import select
import subprocess
import tempfile
import time

bundle = Path(__file__).resolve().parents[1] / "dist/VeyKite.app/Contents"
version = plistlib.loads((bundle / "Info.plist").read_bytes())["CFBundleShortVersionString"]
with tempfile.TemporaryDirectory() as home:
    # Hold the lock throughout the check. Do not load user settings or connect.
    root = Path(home) / "Library/Application Support/cn.astation.mihomo"
    root.mkdir(parents=True)
    lock = root / "desktop.lock"
    with lock.open("wb") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        process = subprocess.Popen(
            [bundle / "MacOS/VeyKite", "--after-update"],
            cwd=bundle / "MacOS",
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            env={**os.environ, "HOME": home},
        )
        try:
            assert select.select([process.stdout], [], [], 24)[0], "startup timed out"
            assert process.stdout.readline() == f"VeyKite-ready {version}\n".encode()
            time.sleep(0.4)
            assert process.poll() is None and list(root.iterdir()) == [lock]
            print(f"PASS startup handshake {version}, waited for the previous instance")
        finally:
            process.terminate()
            process.wait(timeout=8)
