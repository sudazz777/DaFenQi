"""Build a ZIP with Finder-launchable permissions, without macOS build tools."""

import argparse
import stat
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


def build(destination: Path) -> None:
    root = Path(__file__).resolve().parents[1]
    files = (
        "README.md",
        "install-macos.command",
        "uninstall-macos.command",
        "scripts/OptimizedMediaDiagnostic.lua",
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(destination, "w", compression=ZIP_DEFLATED) as archive:
        for relative in files:
            entry = ZipInfo("DaFenQi-macOS/" + relative)
            entry.create_system = 3  # Unix permissions, also honored by Archive Utility.
            mode = 0o755 if relative.endswith(".command") else 0o644
            entry.external_attr = (stat.S_IFREG | mode) << 16
            entry.compress_type = ZIP_DEFLATED
            archive.writestr(entry, (root / relative).read_bytes())
    print(destination.resolve())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Output ZIP path")
    build(parser.parse_args().output)
