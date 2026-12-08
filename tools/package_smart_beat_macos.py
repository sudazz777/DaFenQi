"""Build the Resolve-native IBT macOS package, including corresponding source."""

import argparse
import json
import tarfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "plugins/智能踩点助手"
COMMIT = "92df3ceaa94aa73a8bf03edf751a790bc87b157f"


def build(output, ibt, source):
    manifest = json.loads((PLUGIN / "plugin.json").read_text(encoding="utf-8"))
    version, entry = manifest["version"], manifest["entry"]
    if (PLUGIN / entry).read_bytes().splitlines()[0] != f"-- DaFenQi Plugin Version: {version}".encode():
        raise ValueError("智能踩点助手脚本版本与清单不一致")
    with tarfile.open(source, "r:gz") as archive:
        copyright_file = archive.extractfile(f"marsyas-{COMMIT}/COPYING")
        if copyright_file is None:
            raise ValueError("缺少对应源码的 GPL 许可文件")
        license_text = copyright_file.read()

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
        include("ibt", ibt.read_bytes(), executable=True)
        include("COPYING-Marsyas", license_text)
        include("marsyas-source.tar.gz", source.read_bytes(), compress=ZIP_STORED)
        include("build_ibt_macos.sh", (ROOT / "tools/build_ibt_macos.sh").read_bytes(), executable=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--ibt", required=True, type=Path)
    parser.add_argument("--source", required=True, type=Path)
    args = parser.parse_args()
    build(args.output, args.ibt, args.source)
