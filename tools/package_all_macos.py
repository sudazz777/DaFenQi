"""Build the full DaFenQi and the standalone Lua plugin packages for macOS."""

import argparse
import shlex
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from package_srt_macos import LEGACY_NAMES, PLUGINS, ROOT, add_file


SUBTITLE_SEARCH = "字幕检索.lua"
AUTO_BEAT = "自动踩点.lua"
BEAT_HELPER = ".dafenqi-beat-ui"
SCRIPTS = ("优化媒体检测.lua", *(f"{name}.py" for name in PLUGINS.values()), SUBTITLE_SEARCH, AUTO_BEAT)
LEGACY_SCRIPTS = ("OptimizedMediaCleaner.lua", *(f"{name}.py" for name in LEGACY_NAMES.values()))
SUNDAY_IMAGE = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/sundayImage"
ORIGINALS = {
    SUBTITLE_SEARCH: ("SearchSubtitle.lua", "7a7e5578ef840827c67e58ea8cb9d99e5c44b721eb6e62c49f06fa6f5b7c04db"),
    AUTO_BEAT: ("AutoBeat.lua", "2311d42f9317ee3e642db850710cfd52310137fd66502e81d46012234f54261a"),
}

GUIDE = """{title}

包含以下 DaVinci Resolve Studio 插件
{plugins}

安装或更新
在 macOS 上完整解压 ZIP，双击「{install}」。
安装完成后重启 Resolve Studio，从「工作区 → 脚本 → Utility」打开。
相同版本会跳过，更新前会备份已有脚本。安装可离线完成。
若 macOS 阻止打开，请按「系统设置 → 隐私与安全性」中的提示操作。

删除
双击「{remove}」，然后重启 Resolve Studio。
安装包管理的脚本会移到废纸篓。其他脚本、预设、旧版备份、项目和媒体会保留。
如需恢复，可从废纸篓取回脚本，放回下方目录。

用户脚本目录
~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/

{usage}
"""

USAGE = {
    SUBTITLE_SEARCH: ("字幕检索\n在当前时间线选择字幕轨，检索文字或时间码。双击结果即可跳转。\n"
                      "检索功能源自 Sunday映像的「字幕检索」。"),
    AUTO_BEAT: ("自动踩点\n在剪辑页选中一段可见的音乐，打开自动踩点并点击「转为片段标记」。插件按需启动达芬奇分析，成功写入彩色标记后隐藏原生白线。首次使用时请按 macOS 提示授予辅助功能和屏幕录制权限。\n"
                "使用 Resolve Studio 21.2 的内置拍点，支持原速裁切片段和导出节拍 WAV。"),
}


def build_beat_helper() -> bytes:
    with TemporaryDirectory(prefix="dafenqi-build-") as folder:
        output = Path(folder) / BEAT_HELPER
        subprocess.run([
            "/usr/bin/clang", "-std=gnu17", "-arch", "arm64", "-arch", "x86_64",
            "-mmacosx-version-min=13.0", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
            "-framework", "AppKit", "-framework", "ApplicationServices", "-framework", "ImageIO",
            "-framework", "Vision",
            str(ROOT / "tools" / "auto-beat-ui.m"), "-o", str(output),
        ], check=True)
        return output.read_bytes()


def build(destination: Path, *, plugin=None) -> None:
    if plugin is not None:
        name = Path(plugin).stem
        bundle = f"DaFenQi-{name}"
        title = f"DaFenQi {name}"
        files, legacy = (plugin,), ()
        install, remove = "一键安装.command", "一键卸载.command"
    else:
        bundle = "DaFenQi-全部插件"
        title = "DaFenQi 全部插件"
        files, legacy = SCRIPTS, LEGACY_SCRIPTS
        install, remove = "一键安装全部.command", "一键删除全部.command"
    template = (ROOT / "tools/all-plugins.command.in").read_text(encoding="utf-8")
    scripts = {name: (ROOT / "scripts" / name).read_bytes() for name in files}
    if AUTO_BEAT in scripts:
        scripts[BEAT_HELPER] = build_beat_helper()
    guide = GUIDE.format(title=title, install=install, remove=remove,
                         plugins="\n".join(f"• {Path(name).stem}" for name in files),
                         usage="\n\n".join(USAGE[name] for name in files if name in USAGE))
    originals = [name for name in files if name in ORIGINALS]

    destination.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(destination, "w") as archive:
        for operation, filename in (("install", install), ("remove", remove)):
            launcher = (
                template.replace("@OPERATION@", operation)
                .replace("@PACKAGE_NAME@", title)
                .replace("@INSTALL_FILES@", shlex.join(scripts))
                .replace("@LEGACY_FILES@", shlex.join(legacy))
                .replace("@ORIGINAL_PATHS@", shlex.join(f"{SUNDAY_IMAGE}/{ORIGINALS[name][0]}" for name in originals))
                .replace("@ORIGINAL_HASHES@", shlex.join(ORIGINALS[name][1] for name in originals))
                .replace("@ORIGINAL_BACKUPS@", shlex.join(f"{Path(name).stem}-旧版.lua" for name in originals))
            )
            add_file(archive, f"{bundle}/{filename}", launcher.encode("utf-8"), mode=0o755)
        add_file(archive, f"{bundle}/安装说明.txt", guide.encode("utf-8"))
        for name, payload in scripts.items():
            add_file(archive, f"{bundle}/scripts/{name}", payload, mode=0o755 if name == BEAT_HELPER else 0o644)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Output ZIP path")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--subtitle-search", dest="plugin", action="store_const", const=SUBTITLE_SEARCH)
    group.add_argument("--auto-beat", dest="plugin", action="store_const", const=AUTO_BEAT)
    args = parser.parse_args()
    build(args.output, plugin=args.plugin)
