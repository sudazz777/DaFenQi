"""Build the Resolve-native Beat This! Small macOS package."""

import argparse
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "plugins/智能踩点助手"


def build(output, assets):
    manifest = json.loads((PLUGIN / "plugin.json").read_text(encoding="utf-8"))
    version, entry = manifest["version"], manifest["entry"]
    if (PLUGIN / entry).read_bytes().splitlines()[0] != f"-- DaFenQi Plugin Version: {version}".encode():
        raise ValueError("智能踩点助手脚本版本与清单不一致")
    prefix = f"智能踩点助手-macOS-{version}"
    output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(output, "w") as archive:
        def include(name, data, executable=False, compress=ZIP_DEFLATED):
            info = ZipInfo(f"{prefix}/{name}", date_time=(2026, 12, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (0o100755 if executable else 0o100644) << 16
            archive.writestr(info, data, compress_type=compress)

        for name in (entry, "beat_tools.lua", "README.md", "一键安装.command", "一键卸载.command", "移除旧版.command"):
            include(name, (PLUGIN / name).read_bytes(), name.endswith(".command"))
        include("beat-this", (assets / "beat-this").read_bytes(), executable=True)
        include("LICENSE-BeatThis", (PLUGIN / "LICENSE-BeatThis").read_bytes())
        include("mel.bin", (assets / "mel.bin").read_bytes())
        for name in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel",
                     "Data/com.apple.CoreML/weights/weight.bin"]:
            path = Path("BeatThis.mlpackage") / name
            include(str(path), (assets / path).read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--assets", required=True, type=Path)
    args = parser.parse_args()
    build(args.output, args.assets)
