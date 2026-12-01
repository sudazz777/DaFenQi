"""Build the standalone macOS package for the DaVinci smart beat assistant."""

import argparse
import re
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent.parent
MODULE = ROOT / "autobeat"
INSTALLER = ROOT / "tools" / "smart-beat"


def build(output):
    version = re.search(r'__version__ = "([^"]+)"', (MODULE / "__init__.py").read_text()).group(1)
    prefix = f"智能踩点助手-macOS-{version}"
    launcher = ROOT / "scripts" / "智能踩点助手.py"
    files = [(launcher.name, launcher)]
    files.extend((path.name, path) for path in sorted(INSTALLER.iterdir()) if path.is_file())
    files.extend((f"autobeat/{path.name}", path) for path in sorted(MODULE.iterdir())
                 if path.suffix in {".py", ".png"})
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
