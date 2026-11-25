"""Build the standalone macOS package for all DaFenQi plugins."""

import argparse
import shlex
from pathlib import Path
from zipfile import ZipFile

from package_srt_macos import LEGACY_NAMES, PLUGINS, ROOT, add_file


SCRIPTS = ("优化媒体检测.lua", *(f"{name}.py" for name in PLUGINS.values()))
LEGACY_SCRIPTS = ("OptimizedMediaCleaner.lua", *(f"{name}.py" for name in LEGACY_NAMES.values()))
BUNDLE = "DaFenQi-全部插件"

GUIDE = """DaFenQi 全部插件

包含以下 DaVinci Resolve Studio 插件
{plugins}

安装或更新
在 macOS 上完整解压 ZIP，双击「一键安装全部.command」。
安装完成后重启 Resolve Studio，从「工作区 → 脚本 → Utility」打开。
相同版本会跳过，更新前会备份已有脚本。安装可离线完成。
若 macOS 阻止打开，请按「系统设置 → 隐私与安全性」中的提示操作。

删除
双击「一键删除全部.command」，然后重启 Resolve Studio。
三个插件的脚本会移到废纸篓。其他脚本、预设、旧版备份、项目和媒体会保留。
如需恢复，可从废纸篓取回脚本，放回下方目录。

用户脚本目录
~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/
"""


def build(destination: Path) -> None:
    template = (ROOT / "tools/all-plugins.command.in").read_text(encoding="utf-8")
    scripts = {name: (ROOT / "scripts" / name).read_bytes() for name in SCRIPTS}
    guide = GUIDE.format(plugins="\n".join(f"• {Path(name).stem}" for name in SCRIPTS))

    destination.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(destination, "w") as archive:
        for operation, filename in (
            ("install", "一键安装全部.command"),
            ("remove", "一键删除全部.command"),
        ):
            launcher = (
                template.replace("@OPERATION@", operation)
                .replace("@INSTALL_FILES@", shlex.join(SCRIPTS))
                .replace("@LEGACY_FILES@", shlex.join(LEGACY_SCRIPTS))
            )
            add_file(archive, f"{BUNDLE}/{filename}", launcher.encode("utf-8"), mode=0o755)
        add_file(archive, f"{BUNDLE}/安装说明.txt", guide.encode("utf-8"))
        for name, payload in scripts.items():
            add_file(archive, f"{BUNDLE}/scripts/{name}", payload)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Output ZIP path")
    build(parser.parse_args().output)
