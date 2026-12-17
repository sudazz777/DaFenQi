# 智能踩点助手 1.3.0

适用于 Apple 芯片 Mac、macOS 13 及以上和 DaVinci Resolve Studio 21.2。安装包包含 Beat This! Small，使用 Core ML 在本机离线推理，无需安装 Python 或另外下载模型。

## 使用

1. 关闭旧版助手窗口，从「工作区 → 脚本 → 智能踩点助手」打开。选中一段原速正向音乐，点击「识别时间线」。
2. 默认使用「AI 重拍」。点击「创建标记」只写入模型识别的每小节第一拍。普通拍点用于计算整数 BPM 和定位重拍。没有检测到重拍会提示，不会补成等间距的拍点。
3. 默认同步当前时间线内同一源文件的可用音频片段，跳过锁定轨道和不兼容片段。标记覆盖源音乐，向前或向后拉长片段可显示相应重拍。取消同步只处理识别时选择的片段。已有标记会保留，旧版本留下的密集拍点也不会自动清除。
4. 如需校准，把播放头对准一个小节的第一拍，点击「设播放头为鼓点」。离播放头最近的模型重拍将对齐该帧。BPM 留空时整组平移，保留其他重拍的相对距离。手动输入正整数时，根据各小节间的拍数和指定速度向前后重新计算位置。点击「AI 重拍」恢复模型结果。请在创建标记前完成校准。
5. 选择「拍子音频」可导出识别时选段内的原始 AI 重拍 WAV，和该选段开头对齐。

模型识别的小节起点不等同于每次鼓声。节奏含糊、前奏弱或拍号变化时可能漏标或错位。

## 构建与许可

模型来自 [Beat This!](https://github.com/CPJKU/beat_this/tree/b95c8ab0c58c2d9fcfd40508ae8dffbc05ac4f5c) 的 [small0](https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/small0.ckpt)，MIT 许可见 LICENSE-BeatThis。转换脚本校验原始权重。只在构建时需要 Python 依赖，版本见 tools/convert_beat_this.py。

在仓库根目录用下列命令生成安装包。将 small0.ckpt 放在独立构建目录，将上游仓库加入 PYTHONPATH。

```sh
repo="$PWD"
(cd "$build" && python3 "$repo/tools/convert_beat_this.py")
swiftc -O -target arm64-apple-macos13.0 plugins/智能踩点助手/BeatThis.swift -o "$build/beat-this"
codesign -s - -f "$build/beat-this"
python3 tools/package_smart_beat_macos.py dist/smart-beat-macos.zip --assets "$build"
python3 tools/build_plugin_index.py
```
