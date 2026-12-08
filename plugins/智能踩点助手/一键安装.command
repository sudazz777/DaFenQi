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
readonly model_mirror="https://huggingface.co/rtikw/localmusic-assets/resolve/6d717c2deec8527655307910edc602d9f09a80e3/analysis/beat_this-final0.ckpt"
readonly model_sha="8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
    echo '请在原生 Apple Silicon macOS 终端运行此安装程序。'; exit 1;
}
[[ -f "$source_launcher" && -f 下载组件.sh && -f dafenqi_shared/__init__.py && -f autobeat/app.py && -f autobeat/icon.png && -f autobeat/checkmark.png && -f requirements.txt ]] || {
    echo '请先完整解压安装包。'; exit 1;
}
[[ -f launcher/Info.plist && -f launcher/start.py ]] || {
    echo '安装包缺少启动组件，请重新解压后再试。'; exit 1;
}
if [[ -e "$launcher" || -L "$launcher" ]]; then
    [[ ! -L "$launcher" && "$(head -n 1 "$launcher")" == '# AutoBeat managed Resolve launcher v1' ]] || {
        echo '已有同名脚本，请先将该文件改名再安装。'; exit 1;
    }
fi
download_dir="$autob_dir/cache/downloads"
mkdir -p "$autob_dir/models" "$autob_dir/bootstrap" "$runtime" "$download_dir"
if [[ "${DAFENQI_INSTALL_LOG_ACTIVE:-0}" != 1 ]]; then
    export DAFENQI_INSTALL_LOG_ACTIVE=1
    "$BASH" "$package_dir/$(basename "$0")" "$@" 2>&1 | tee -a "$autob_dir/install.log"
    exit
fi
mkdir "$autob_dir/install.lock" || { echo '已有智能踩点助手安装任务正在运行。'; exit 1; }
temporary=''
cleanup() {
    local status=$?
    if [[ -n "$temporary" ]]; then rm -rf -- "$temporary"; fi
    rmdir "$autob_dir/install.lock" 2>/dev/null || true
    if (( status != 0 )); then
        printf '安装未完成。已保留可用环境与下载进度。日志位于 %s\n' "$autob_dir/install.log"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
temporary="$(mktemp -d "$autob_dir/.install.XXXXXX")"

source "$package_dir/下载组件.sh"

if [[ -f "$autob_dir/app.lock" ]]; then
    app_pid="$(head -n 1 "$autob_dir/app.lock")"
    if [[ "$app_pid" =~ ^[0-9]+$ ]] && /bin/ps -p "$app_pid" -o command= | /usr/bin/grep -Eq 'autobeat\.app|/AutoBeat\.app/Contents/MacOS/AutoBeat'; then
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
if [[ ! -x "$base_python" ]]; then
    echo '正在安装 Python…'
    "$uv" python install --no-bin 3.12
fi
package_python="$runtime/.venv/bin/python"
echo '正在创建虚拟环境或复用已有环境…'
if [[ ! -x "$package_python" ]]; then "$uv" venv --python "$base_python" "$runtime/.venv"; fi

echo '正在安装运行依赖…'
"$uv" pip install --python "$package_python" -r "$package_dir/requirements.txt"
echo '校验本地模型…'
download "$model_mirror" "$model_sha" "$autob_dir/models/final0.ckpt" 600 "$model_url"
echo '正在验证运行环境…'
mkdir -p "$temporary/app/autobeat"
cp -R "$package_dir/dafenqi_shared" "$temporary/app/"
cp "$package_dir/autobeat/"*.py "$package_dir/autobeat/icon.png" "$package_dir/autobeat/checkmark.png" "$temporary/app/autobeat/"
bundle="$temporary/app/AutoBeat.app/Contents"
mkdir -p "$bundle/MacOS"
cp "$package_dir/launcher/Info.plist" "$bundle/Info.plist"
cp "$package_dir/launcher/start.py" "$temporary/app/start.py"
# Give Launch Services the Python executable's application identity before Qt starts.
cp -cL "$package_python" "$bundle/MacOS/AutoBeat" || cp -L "$package_python" "$bundle/MacOS/AutoBeat"
ln -s "$runtime/.venv/pyvenv.cfg" "$bundle/pyvenv.cfg"
ln -s "$runtime/.venv/lib" "$bundle/lib"
"$bundle/MacOS/AutoBeat" -E -B - "$temporary/app" <<'PY'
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
test -x "$autob_dir/current/.venv/bin/python"
test -x "$autob_dir/current/app/AutoBeat.app/Contents/MacOS/AutoBeat"
test -f "$autob_dir/current/app/autobeat/app.py"
echo '清理旧版试听和波形组件…'
"$uv" pip uninstall --python "$package_python" PySide6 PySide6-Addons pyqtgraph
"$uv" cache clean PySide6 PySide6-Addons pyqtgraph
if [[ -f "$previous_launcher" && ! -L "$previous_launcher" &&
      "$(head -n 1 "$previous_launcher")" == '# AutoBeat managed Resolve launcher v1' ]]; then
    rm -f -- "$previous_launcher"
fi
echo '智能踩点助手基础功能已安装。'
printf '已核对脚本入口 %s\n' "$launcher"
echo '请重启达芬奇，再从「工作区 → 脚本 → 智能踩点助手」打开。'
