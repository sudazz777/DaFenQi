#!/bin/bash
set -euo pipefail
umask 077
cd -- "$(dirname -- "$0")"

readonly root="$HOME/Library/Application Support/DaFenQi"
readonly target="$root/BeatAssistant"
readonly scripts="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
readonly entry='智能踩点助手.lua'
readonly marker='-- DaFenQi Plugin Version: '

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo '此安装包适用于 Apple 芯片 Mac。'; exit 1; }
[[ -f "$entry" && -f beat_tools.lua && -x beat-this && -f LICENSE-BeatThis && -f mel.bin && -f BeatThis.mlpackage/Manifest.json && -f BeatThis.mlpackage/Data/com.apple.CoreML/weights/weight.bin && -f BeatThis.mlpackage/Data/com.apple.CoreML/model.mlmodel ]] || { echo '安装包不完整。'; exit 1; }
/usr/bin/codesign --verify ./beat-this
if [[ -e "$scripts/$entry" || -L "$scripts/$entry" ]]; then
    [[ ! -L "$scripts/$entry" && "$(head -n 1 "$scripts/$entry")" == "$marker"* ]] || {
        echo '脚本目录里有非本插件的同名文件。'; exit 1;
    }
fi
if [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" && -f "$target/.dafenqi-beat-assistant" ]] || {
        echo '插件目录里有其他文件，请先核查路径。'; exit 1;
    }
fi

mkdir -p "$root" "$scripts"
mkdir "$root/.beat-assistant-install.lock" || { echo '已有安装或卸载正在运行。'; exit 1; }
temporary=''
launcher=''
cleanup() {
    if [[ -n "$temporary" ]]; then /bin/rm -rf -- "$temporary"; fi
    if [[ -n "$launcher" ]]; then /bin/rm -f -- "$launcher"; fi
    rmdir "$root/.beat-assistant-install.lock"
}
trap cleanup EXIT
temporary="$(mktemp -d "$root/.beat-assistant.XXXXXX")"
launcher="$(mktemp "$scripts/.beat-assistant.XXXXXX")"
cp "$entry" "$launcher"
chmod 644 "$launcher"
mkdir "$temporary/new"
cp -Rp beat_tools.lua beat-this BeatThis.mlpackage mel.bin LICENSE-BeatThis "$temporary/new/"
: > "$temporary/new/.dafenqi-beat-assistant"

if [[ -e "$scripts/智能踩点助手.py" || -e "$HOME/Library/Application Support/AutoBeat" ]]; then
    /bin/bash ./移除旧版.command
fi

if [[ -d "$target" ]]; then mv "$target" "$temporary/old"; fi
if ! mv "$temporary/new" "$target"; then
    if [[ -d "$temporary/old" ]]; then mv "$temporary/old" "$target"; fi
    exit 1
fi
if ! mv -f "$launcher" "$scripts/$entry"; then
    mv "$target" "$temporary/new"
    if [[ -d "$temporary/old" ]]; then mv "$temporary/old" "$target"; fi
    exit 1
fi
cmp "$entry" "$scripts/$entry"
echo '已安装智能踩点助手。请从达芬奇的「工作区 → 脚本」打开。'
