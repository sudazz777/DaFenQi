#!/bin/bash

# 获取当前脚本所在目录
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 设置目标路径
destination="/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"

# 检查目标路径是否存在，如果不存在则创建
if [ ! -d "${destination}" ]; then
    mkdir -p "${destination}"
fi

# 执行复制操作
cp -R "${script_dir}/sundayImage" "${destination}"
