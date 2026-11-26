"""Build the two independent SRT plugin packages for macOS."""

import argparse
from pathlib import Path
from stat import S_IFREG
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
PLUGINS = {
    "srt-to-plain-text": "SRT 转普通文本",
    "srt-subtitle-style-presets": "字幕样式预设",
}

LEGACY_NAMES = {"srt-subtitle-style-presets": "SRT 字幕样式预设"}

GUIDE = """{name}

安装
在 macOS 上完整解压 ZIP，双击「一键安装.command」。重启 Resolve Studio 后，
从「工作区 → 脚本 → Utility → {name}」打开。
若 macOS 阻止打开，请按「系统设置 → 隐私与安全性」中的提示操作。

卸载
双击「一键卸载.command」，然后重启 Resolve。
卸载会把本插件脚本移到废纸篓，保留旧版备份和预设数据。{extra}

用户脚本目录
~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/
"""


def add_file(archive, name, data, mode=0o644):
    entry = ZipInfo(name)
    entry.create_system = 3
    entry.external_attr = (S_IFREG | mode) << 16
    archive.writestr(entry, data, compress_type=ZIP_DEFLATED)


def build(output_dir):
    output_dir.mkdir(parents=True, exist_ok=True)
    template = (ROOT / "tools/srt-macos.command.in").read_text(encoding="utf-8")
    for plugin_id, name in PLUGINS.items():
        script_name = f"{name}.py"
        source = (ROOT / "scripts" / script_name).read_bytes()
        base = f"{plugin_id}/"
        with ZipFile(output_dir / f"{plugin_id}.zip", "w") as archive:
            add_file(archive, base + script_name, source)
            for operation, filename in (
                ("install", "一键安装.command"), ("uninstall", "一键卸载.command")
            ):
                launcher = (template.replace("@PLUGIN_NAME@", name)
                            .replace("@PLUGIN_ID@", plugin_id)
                            .replace("@LEGACY_NAME@", LEGACY_NAMES.get(plugin_id, ""))
                            .replace("@OPERATION@", operation))
                add_file(archive, base + filename, launcher.encode("utf-8"), mode=0o755)
            extra = ("\n\n共用样式预设\n在列表中选择预设，查看字体和字色。SRT 字幕与普通「文本」共用列表。\n"
                     "同类型套用保存的样式。跨类型转换字体、描边、阴影及双方都支持的位置。\n"
                     "如果目标字幕轨缺少效果结构，先在该轨设置一次对应效果，再重新套用。\n"
                     "点上方的「SRT 字幕」或「普通文本」切换套用目标。\n"
                     "在列表中选中预设，点击「删除预设」并确认，可删除该预设保存的全部样式。\n"
                     "默认套用整套预设，也可单独勾选字体、位置、描边或阴影。\n"
                     "普通文本之间还可以单独勾选「字色」。字幕轨整套样式包含轨道字色。\n"
                     "字幕轨模式：选择时间线及字幕轨，校验通过后覆盖目标时间线。\n"
                     "普通文本模式：在剪辑页选中一条普通「文本」标题，再在时间线副本套用。"
                     if plugin_id in LEGACY_NAMES else
                     "\n\n转换字幕\n插件先校验转换结果，再删除原时间线，并让结果沿用原名。\n"
                     "若其他时间线引用原时间线，或渲染队列中有对应任务，插件会停止替换。\n"
                     "转换会保留字幕字色。选择整轨转换会隐藏原字幕轨。转换选中字幕只隐藏对应的片段。")
            add_file(archive, base + "安装说明.txt", GUIDE.format(name=name, extra=extra).encode("utf-8"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output_dir", type=Path)
    build(parser.parse_args().output_dir)
