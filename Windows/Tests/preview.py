"""Exercise the embedded UI using synthetic data in a disposable headless browser profile."""
import pathlib, subprocess, tempfile, sys
from concurrent.futures import ThreadPoolExecutor

base = pathlib.Path(__file__).resolve().parent
ui = base.parent / "UI"
out = base.parents[1] / ".build" / "flow-win-check"
out.mkdir(parents=True, exist_ok=True)
page = (ui / "index.html").read_text().replace("/*STYLE*/", (ui / "flow.css").read_text()).replace(
    "/*SCRIPT*/", (base / "Interface.js").read_text() + "\n" + (ui / "flow.js").read_text()).replace("FLOWNONCE", "TestFixtureOnly00")
preview = out / "mock.html"
preview.write_text(page)
browser = sys.argv[1] if len(sys.argv) > 1 else "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

def run(i):
    with tempfile.TemporaryDirectory() as profile:
        options = ["--headless", "--user-data-dir=" + profile, "--no-first-run", "--no-default-browser-check",
                   "--disable-background-networking", "--disable-component-update", "--disable-sync", "--window-size=684,564",
                   "--disable-extensions", "--force-device-scale-factor=1", "--hide-scrollbars", "--disable-gpu"]
        options += ["--dump-dom"] if i == 9 else ["--screenshot=" + str(out / f"preview-{i}.png")]
        result = subprocess.run([browser,*options,preview.as_uri()+"#"+str(i)], check=True, capture_output=True, timeout=35)
        if i == 9:
            if b'data-check="passed"' not in result.stdout:
                raise RuntimeError(result.stdout[:600])
            print("PASS  UI navigation, node search/selection, latency sorting, masked input, rules, logs, test links and escaping")
with ThreadPoolExecutor(max_workers=2) as pool:
    list(pool.map(run,[9,0,2,1,3,4,5]))
