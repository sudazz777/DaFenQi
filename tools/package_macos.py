"""Build a ZIP with Finder-launchable permissions, without macOS build tools."""

import argparse
import stat
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
from plugin_packages import ROOT, script_source


def build(destination: Path) -> None:
    files = (
        "README.md",
        "安装说明.txt",
        "一键安装.command",
        "一键卸载.command",
        "scripts/优化媒体检测.lua",
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(destination, "w", compression=ZIP_DEFLATED) as archive:
        for relative in files:
            entry = ZipInfo("DaFenQi-macOS/" + relative)
            entry.create_system = 3  # Unix permissions, also honored by Archive Utility.
            mode = 0o755 if relative.endswith(".command") else 0o644
            entry.external_attr = (stat.S_IFREG | mode) << 16
            entry.compress_type = ZIP_DEFLATED
            payload = script_source(Path(relative).name) if relative.startswith("scripts/") else (ROOT / relative).read_bytes()
            archive.writestr(entry, payload)
    print(destination.resolve())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Output ZIP path")
    build(parser.parse_args().output)
