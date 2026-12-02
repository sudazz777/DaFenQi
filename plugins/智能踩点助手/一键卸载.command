#!/bin/bash
set -euo pipefail
umask 077
readonly autob_dir="$HOME/Library/Application Support/AutoBeat"
readonly launcher_dir="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
readonly launcher="$launcher_dir/智能踩点助手.py"
readonly previous_launcher="$launcher_dir/AutoBeat 智能踩点助手.py"
if [[ -L "$autob_dir" ]]; then
    echo '智能踩点助手目录是符号链接，请先核查安装位置。'; exit 1
fi
if [[ -f "$autob_dir/app.lock" ]]; then
    app_pid="$(head -n 1 "$autob_dir/app.lock")"
    if [[ "$app_pid" =~ ^[0-9]+$ ]] && /bin/ps -p "$app_pid" -o command= | /usr/bin/grep -Eq 'autobeat\.app|/AutoBeat\.app/Contents/MacOS/AutoBeat'; then
        echo '请先关闭智能踩点助手窗口，再卸载。'; exit 1
    fi
fi
if [[ -d "$autob_dir/install.lock" ]]; then echo '请先等待安装任务退出。'; exit 1; fi
if [[ ! -d "$autob_dir" && ! -f "$launcher" && ! -f "$previous_launcher" ]]; then echo '没有找到已安装的智能踩点助手。'; exit 0; fi
if [[ -e "$launcher" || -L "$launcher" ]]; then
    [[ ! -L "$launcher" && "$(head -n 1 "$launcher")" == '# AutoBeat managed Resolve launcher v1' ]] || {
        echo '同名脚本不属于此安装包，请先核查文件。'; exit 1;
    }
fi
mkdir -p "$HOME/.Trash"
trash="$(mktemp -d "$HOME/.Trash/AutoBeat.XXXXXX")"
moved=()
for candidate in "$launcher" "$previous_launcher"; do
    if [[ -f "$candidate" && ! -L "$candidate" &&
          "$(head -n 1 "$candidate")" == '# AutoBeat managed Resolve launcher v1' ]]; then
        if ! mv "$candidate" "$trash/"; then
            for path in "${moved[@]+"${moved[@]}"}"; do mv "$trash/$(basename "$path")" "$path"; done
            exit 1
        fi
        moved+=("$candidate")
    fi
done
if [[ -d "$autob_dir" ]] && ! mv "$autob_dir" "$trash/"; then
    for path in "${moved[@]+"${moved[@]}"}"; do mv "$trash/$(basename "$path")" "$path"; done
    exit 1
fi
retired="$trash/AutoBeat"
if [[ -d "$retired" ]]; then
    # Reclaim disk space immediately. Only remove the assistant's managed downloads and runtimes.
    /bin/rm -rf -- "$retired/models" "$retired/cache" "$retired/bootstrap" "$retired/python" "$retired"/runtime-*
fi
echo '已删除智能踩点助手下载的模型、缓存和独立运行环境。启动脚本和配置已移到废纸篓。'
echo '重新打开达芬奇后，脚本菜单会更新。'
