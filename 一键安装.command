#!/bin/bash
set -euo pipefail

# Compatible with the Bash 3.2 supplied by macOS. No sudo or downloads needed.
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

temp_file=""
cleanup() {
    if [[ -n "$temp_file" && -f "$temp_file" ]]; then rm -f "$temp_file"; fi
}
failed() {
    local status=$?
    trap - ERR
    show_message '安装失败' '安装未完成。请查看终端窗口中的错误信息，检查安装包是否完整、用户脚本目录是否可写，然后重试。'
    exit "$status"
}
trap cleanup EXIT
trap failed ERR

if [[ "$(uname -s)" != 'Darwin' ]]; then
    show_message '无法安装' '这个安装程序仅支持 macOS。'
    exit 1
fi

task_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
source_path="$task_dir/scripts/优化媒体检测.lua"
if [[ ! -f "$source_path" ]]; then source_path="$task_dir/plugins/optimized-media/优化媒体检测.lua"; fi
scripts_dir="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
target_path="$scripts_dir/优化媒体检测.lua"

if [[ ! -s "$source_path" ]]; then
    show_message '安装包不完整' '请先完整解压 ZIP，再双击「一键安装.command」。请保留同目录下的 scripts 文件夹，具体步骤见旁边的「安装说明.txt」。'
    exit 1
fi
mkdir -p "$scripts_dir"

if [[ -L "$target_path" || ( -e "$target_path" && ! -f "$target_path" ) ]]; then
    show_message '无法安装' '安装目标不是普通文件。请检查 Utility 目录下的 优化媒体检测.lua 后重试。'
    exit 1
fi

backup_note=''
if [[ -f "$target_path" ]] && cmp -s "$source_path" "$target_path"; then
    result='已安装相同版本，无需更新。'
else
    # Stage and verify the complete payload before replacing the installed file.
    temp_file="$(mktemp "$scripts_dir/.OptimizedMediaCleaner.install.XXXXXX")"
    cp "$source_path" "$temp_file"
    chmod 644 "$temp_file"
    cmp "$source_path" "$temp_file"
    if [[ -f "$target_path" ]]; then
        backup_path="$(mktemp "$scripts_dir/.OptimizedMediaCleaner.backup.XXXXXX")"
        cp -p "$target_path" "$backup_path"
        backup_note="
旧版本备份：$backup_path"
    fi
    mv -f "$temp_file" "$target_path"
    temp_file=''
    result='优化媒体清理插件安装完成。'
fi


# Preserve the old English-named entry as a hidden backup after the new entry is installed.
legacy_path="$scripts_dir/OptimizedMediaCleaner.lua"
if [[ -f "$legacy_path" && ! -L "$legacy_path" ]]; then
    legacy_backup="$(mktemp "$scripts_dir/.OptimizedMediaCleaner.renamed.XXXXXX")"
    mv "$legacy_path" "$legacy_backup"
    backup_note="$backup_note
旧英文入口备份：$legacy_backup"
fi

show_message 'DaFenQi 安装完成' "$result

重启 DaVinci Resolve Studio，打开项目，选择：
工作区 → 脚本 → Utility → 优化媒体检测

运行后点击「扫描所有项目」。清理操作只移到废纸篓，不会自动清空。

安装位置：$target_path$backup_note"
