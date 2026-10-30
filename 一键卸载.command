#!/bin/bash
set -euo pipefail

show_message() {
    printf '%s\n' "$2"
    if command -v osascript >/dev/null 2>&1; then
        osascript - "$1" "$2" <<'APPLESCRIPT' >/dev/null 2>&1 || true
on run argv
    display dialog (item 2 of argv) with title (item 1 of argv) buttons {"好"} default button "好"
end run
APPLESCRIPT
    fi
}

failed() {
    local status=$?
    trap - ERR
    show_message '卸载失败' '卸载未完成。请查看终端窗口中的错误信息，检查脚本文件和废纸篓是否可写，然后重试。'
    exit "$status"
}
trap failed ERR

if [[ "$(uname -s)" != 'Darwin' ]]; then
    show_message '无法卸载' '这个卸载程序仅支持 macOS。'
    exit 1
fi

scripts_dir="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
target_path="$scripts_dir/OptimizedMediaDiagnostic.lua"

if [[ -L "$target_path" || ( -e "$target_path" && ! -f "$target_path" ) ]]; then
    show_message '无法卸载' '安装目标不是普通文件。请检查 Utility 目录下的 OptimizedMediaDiagnostic.lua 后重试。'
    exit 1
fi
if [[ ! -f "$target_path" ]]; then
    show_message '无需卸载' '没有找到已安装的 OptimizedMediaDiagnostic 脚本，可能已经卸载。'
    exit 0
fi

# Move only our installed script. Keep backups and every other Resolve script.
mkdir -p "$HOME/.Trash"
trash_dir="$(mktemp -d "$HOME/.Trash/DaFenQi-Uninstall.XXXXXX")"
mv "$target_path" "$trash_dir/OptimizedMediaDiagnostic.lua"

show_message 'DaFenQi 卸载完成' "插件脚本已移到废纸篓。重启 Resolve 后菜单中的脚本项会消失。

如需恢复，可从以下位置取回脚本，放回原安装目录：
$trash_dir/OptimizedMediaDiagnostic.lua

原有脚本备份文件已保留。"
