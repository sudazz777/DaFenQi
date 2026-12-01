#!/bin/bash
set -euo pipefail
umask 077
cd -- "$(dirname -- "$0")"
readonly package_dir="$(pwd -P)"
readonly autob_dir="$HOME/Library/Application Support/AutoBeat"
readonly source_launcher="智能踩点助手.py"
readonly launcher_dir="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
readonly launcher="$launcher_dir/$source_launcher"
readonly previous_launcher="$launcher_dir/AutoBeat 智能踩点助手.py"
readonly version="1.0.0"
readonly runtime="$autob_dir/runtime-$version"
readonly uv_version="0.13.10"
readonly uv_sha="2a9ff188b442419c7aadebc445fcc1f287b25f99af50fa6d563b90cc0047b7cf"
readonly uv_url="https://files.pythonhosted.org/packages/5b/d6/78204b698ed27b425b9660105af4b388a379b0435ea2e77e783feca3f180/uv-0.13.10-py3-none-macosx_11_0_arm64.whl"
readonly model_url="https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/final0.ckpt"
readonly model_sha="8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"
readonly drum_sha="8726e21a993978c7ba086d3872e7608d7d5bfca646ca4aca459ffda844faa8b4"
readonly drum_file="955717e8-8726e21a.th"

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
    echo '请在原生 Apple Silicon macOS 终端运行此安装程序。'; exit 1;
}
[[ $# -le 1 && ( $# -eq 0 || "$1" == --demucs ) ]] || exit 2
[[ -f "$source_launcher" && -f autobeat/app.py && -f autobeat/icon.png && -f autobeat/checkmark.png && -f requirements.txt ]] || {
    echo '请先完整解压安装包。'; exit 1;
}
if [[ -e "$launcher" || -L "$launcher" ]]; then
    [[ ! -L "$launcher" && "$(head -n 1 "$launcher")" == '# AutoBeat managed Resolve launcher v1' ]] || {
        echo '已有同名脚本，请先将该文件改名再安装。'; exit 1;
    }
fi
mkdir -p "$autob_dir/models" "$autob_dir/bootstrap" "$runtime"
mkdir "$autob_dir/install.lock" || { echo '已有智能踩点助手安装任务正在运行。'; exit 1; }
temporary=''
cleanup() {
    if [[ -n "$temporary" ]]; then rm -rf -- "$temporary"; fi
    rmdir "$autob_dir/install.lock" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
temporary="$(mktemp -d "$autob_dir/.install.XXXXXX")"

hash_ok() {
    local file="$1" expected="$2" actual
    [[ -f "$file" ]] || return 1
    actual="$(/usr/bin/shasum -a 256 "$file")"
    [[ "${actual%% *}" == "$expected" ]]
}

download() {
    local address="$1" digest="$2" target="$3"
    if hash_ok "$target" "$digest"; then return; fi
    /usr/bin/curl --fail --silent --show-error --location --retry 2 --max-time 360 \
        --proto '=https' --tlsv1.2 "$address" -o "$temporary/download"
    hash_ok "$temporary/download" "$digest" || { echo '下载文件校验失败，安装停止。'; exit 1; }
    /bin/mv -f -- "$temporary/download" "$target"
}

if [[ -f "$autob_dir/app.lock" ]]; then
    app_pid="$(head -n 1 "$autob_dir/app.lock")"
    if [[ "$app_pid" =~ ^[0-9]+$ ]] && /bin/ps -p "$app_pid" -o command= | /usr/bin/grep -q 'autobeat.app'; then
        echo '请先关闭正在运行的智能踩点助手窗口。'; exit 1
    fi
fi

echo '准备独立 Python 环境…'
uv="$autob_dir/bootstrap/uv"
if [[ ! -x "$uv" || "$("$uv" --version)" != "uv $uv_version "* ]]; then
    wheel="$temporary/uv.whl"
    download "$uv_url" "$uv_sha" "$wheel"
    /usr/bin/unzip -p "$wheel" '*/scripts/uv' >"$temporary/uv"
    chmod 700 "$temporary/uv"
    "$temporary/uv" --version
    /bin/mv -f -- "$temporary/uv" "$uv"
fi
export UV_PYTHON_INSTALL_DIR="$autob_dir/python"
export UV_CACHE_DIR="$autob_dir/bootstrap/cache"
export UV_PYTHON_BIN_DIR="$autob_dir/bootstrap/bin"
base_python="$autob_dir/python/cpython-3.12-macos-aarch64-none/bin/python3.12"
if [[ ! -x "$base_python" ]]; then "$uv" python install --no-bin 3.12; fi
package_python="$runtime/.venv/bin/python"
if [[ ! -x "$package_python" ]]; then "$uv" venv --python "$base_python" "$runtime/.venv"; fi

requirements="$package_dir/requirements.txt"
if [[ "${1:-}" == --demucs ]]; then requirements="$package_dir/requirements-demucs.txt"; fi
"$uv" pip install --python "$package_python" -r "$requirements"
echo '校验本地模型…'
download "$model_url" "$model_sha" "$autob_dir/models/final0.ckpt"
if [[ "${1:-}" == --demucs ]]; then
    mkdir -p "$autob_dir/models/demucs"
    download "https://dl.fbaipublicfiles.com/demucs/hybrid_transformer/$drum_file" \
        "$drum_sha" "$autob_dir/models/demucs/$drum_file"
fi
mkdir -p "$temporary/app/autobeat"
cp "$package_dir/autobeat/"*.py "$package_dir/autobeat/icon.png" "$package_dir/autobeat/checkmark.png" "$temporary/app/autobeat/"
"$package_python" -B - "$temporary/app" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from autobeat.app import Window
from beat_this.inference import Audio2Beats
import librosa, imageio_ffmpeg
assert imageio_ffmpeg.get_ffmpeg_exe()
PY
mkdir -p "$launcher_dir"
if [[ -d "$runtime/app" ]]; then mv "$runtime/app" "$temporary/prior_app"; fi
if ! mv "$temporary/app" "$runtime/app"; then
    if [[ -d "$temporary/prior_app" ]]; then mv "$temporary/prior_app" "$runtime/app"; fi
    exit 1
fi
"$package_python" -B - "$autob_dir" "$runtime" <<'PY'
import os, sys
from pathlib import Path
root, runtime = map(Path, sys.argv[1:])
temporary = root / f".current-{os.getpid()}"
try:
    temporary.symlink_to(runtime.name)
    temporary.replace(root / "current")
finally:
    temporary.unlink(missing_ok=True)
PY
cp "$package_dir/$source_launcher" "$launcher"
chmod 644 "$launcher"
cmp "$package_dir/$source_launcher" "$launcher"
if [[ -f "$previous_launcher" && ! -L "$previous_launcher" &&
      "$(head -n 1 "$previous_launcher")" == '# AutoBeat managed Resolve launcher v1' ]]; then
    backup_dir="$(mktemp -d "$autob_dir/previous-launcher.XXXXXX")"
    mv "$previous_launcher" "$backup_dir/"
fi
echo '智能踩点助手安装完成。请从达芬奇的「工作区 → 脚本 → 智能踩点助手」打开。如果菜单尚未刷新，请重启达芬奇。'
