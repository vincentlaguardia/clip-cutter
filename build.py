"""Pack everything in app/ into the single file people run: install-clip-cutter.sh"""
import base64
import textwrap
from pathlib import Path

ROOT = Path(__file__).resolve().parent
icon = base64.b64encode((ROOT / "app/icon.icns").read_bytes()).decode()
parts = {
    "@@SERVER@@\n": (ROOT / "app/server.py").read_text("utf-8"),
    "@@PAGE@@\n": (ROOT / "app/index.html").read_text("utf-8"),
    "@@ICON@@\n": "\n".join(textwrap.wrap(icon, 100)) + "\n",
}
script = (ROOT / "installer-template.sh").read_text("utf-8")
for marker, text in parts.items():
    assert script.count(marker) == 1 and "CLIPCUTTER_EOF" not in text
    script = script.replace(marker, text)
(ROOT / "install-clip-cutter.sh").write_text(script, "utf-8")
print("Built install-clip-cutter.sh")
