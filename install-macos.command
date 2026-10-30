#!/bin/bash
set -euo pipefail
task_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
scripts_dir="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
mkdir -p "$scripts_dir"
cp -i "$task_dir/scripts/OptimizedMediaDiagnostic.lua" "$scripts_dir/OptimizedMediaDiagnostic.lua"
printf '%s\n' '只读诊断脚本已安装。重启 Resolve，打开项目，选择 工作区 > 脚本 > Utility > OptimizedMediaDiagnostic。' '此版本没有删除功能；运行后在桌面生成诊断报告。'
