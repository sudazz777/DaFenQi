# 智能踩点助手 1.3.2

适用于 Apple 芯片 Mac、macOS 13 及以上和 DaVinci Resolve Studio 21.2。安装包包含 Beat This! Small，使用 Core ML 在本机离线推理，无需安装 Python 或另外下载模型。

## 使用

1. 关闭旧版助手窗口，从「工作区 → 脚本 → 智能踩点助手」打开。选中一段原速正向音乐，点击「识别时间线」。
2. 默认勾选「假定拍子无变化」。插件根据 AI 重拍估计稳定的小节长度和起点，补齐间隔内漏掉的重拍、过滤不合拍的密集点。显示的整数 BPM 和每小节拍数是估计值。检测到的重拍太少、无法拟合间距时保留原始结果。取消勾选可保留变速音乐的原始重拍。
3. 点击「创建标记」将重拍写入整首音乐。默认同步当前时间线内同一源文件的可用音频片段，跳过锁定轨道和不兼容片段。取消同步只处理识别时选中的片段。已有标记会保留。请在没有旧拍点的片段上比较新旧结果。
4. 如需校准，把播放头对准小节第一拍，点击「设播放头为鼓点」。固定模式会以此帧为基准向两侧等间隔排列，BPM 留空使用估算值，也可以输入正整数。取消固定模式后，留空会将原始重拍整体平移，指定 BPM 会保留检测到的各小节拍数。点击「恢复自动定位」即可取消校准。

支持同一首音乐在一层复合片段内连续剪切、重复和交叉淡变。助手按内部剪口映射原曲拍点，不拆分片段，不对淡变做混音分析。复合片段只同步到内容及剪口一致的同一复合来源。多曲混合、嵌套、空隙、变速或重叠音轨请进入复合片段后单选原音乐。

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
