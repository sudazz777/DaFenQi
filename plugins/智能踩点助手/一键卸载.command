#!/bin/bash
set -euo pipefail

root="$HOME/Library/Application Support/DaFenQi"
target="$root/BeatAssistant"
entry="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/智能踩点助手.lua"
marker='-- DaFenQi Plugin Version: '

if [[ -e "$entry" || -L "$entry" ]]; then
    [[ ! -L "$entry" && "$(head -n 1 "$entry")" == "$marker"* ]] || {
        echo '脚本目录里有非本插件的同名文件。'; exit 1;
    }
fi
if [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" && -f "$target/.dafenqi-beat-assistant" ]] || {
        echo '插件目录里有其他文件，请先核查路径。'; exit 1;
    }
fi
if [[ ! -d "$root" ]]; then exit 0; fi
mkdir "$root/.beat-assistant-install.lock" || { echo '已有安装或卸载正在运行。'; exit 1; }
trap 'rmdir "$root/.beat-assistant-install.lock"' EXIT
/bin/rm -f -- "$entry"
/bin/rm -rf -- "$target"
echo '已卸载智能踩点助手。'
