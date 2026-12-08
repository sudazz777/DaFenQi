"""Build the standalone macOS package for the DaVinci smart beat assistant."""

import argparse
import json
import re
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "plugins/智能踩点助手"
MODULE = PLUGIN / "autobeat"


def build(output):
    version = re.search(r'__version__ = "([^"]+)"', (MODULE / "__init__.py").read_text()).group(1)
    manifest = json.loads((PLUGIN / "plugin.json").read_text(encoding="utf-8"))
    if version != manifest["version"]:
        raise ValueError("智能踩点助手的 Python 版本号与插件清单不一致")
    prefix = f"智能踩点助手-macOS-{version}"
    launcher = PLUGIN / "智能踩点助手.py"
    files = [(launcher.name, launcher)]
    files.extend((name, PLUGIN / name) for name in (
        "README.md", "requirements.txt", "requirements-tags.txt", "requirements-demucs.txt",
        "一键安装.command", "一键卸载.command",
        "launcher/Info.plist", "launcher/start.py",
    ))
    files.extend((f"autobeat/{path.name}", path) for path in sorted(MODULE.iterdir())
                 if path.suffix in {".py", ".png"})
    shared = ROOT / "shared/python/dafenqi_shared"
    files.extend((f"dafenqi_shared/{path.name}", path) for path in sorted(shared.glob("*.py")))
    files.append(("下载组件.sh", ROOT / "shared/shell/downloads.sh"))
    output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(output, "w") as archive:
        for name, path in files:
            entry = ZipInfo(f"{prefix}/{name}", date_time=(2026, 12, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = (0o100755 if path.suffix == ".command" else 0o100644) << 16
            archive.writestr(entry, path.read_bytes(), compress_type=ZIP_DEFLATED)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    build(parser.parse_args().output)
