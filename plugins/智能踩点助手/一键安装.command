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
readonly catalog_url="https://huggingface.co/laion/larger_clap_general/resolve/ada0c23a36c4e8582805bb38fec3905903f18b41"
readonly drum_sha="8726e21a993978c7ba086d3872e7608d7d5bfca646ca4aca459ffda844faa8b4"
readonly drum_file="955717e8-8726e21a.th"

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
    echo '请在原生 Apple Silicon macOS 终端运行此安装程序。'; exit 1;
}
install_tags=0
install_demucs=0
for option in "$@"; do
    case "$option" in
        --tags) install_tags=1 ;;
        --demucs) install_demucs=1 ;;
        *) echo '用法：一键安装.command [--tags] [--demucs]' >&2; exit 2 ;;
    esac
done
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
export HF_HOME="$autob_dir/cache/huggingface"
export HF_HUB_OFFLINE=1
base_python="$autob_dir/python/cpython-3.12-macos-aarch64-none/bin/python3.12"
if [[ ! -x "$base_python" ]]; then
    echo '正在安装 Python…'
    "$uv" python install --no-bin 3.12
fi
package_python="$runtime/.venv/bin/python"
echo '正在创建虚拟环境或复用已有环境…'
if [[ ! -x "$package_python" ]]; then "$uv" venv --python "$base_python" "$runtime/.venv"; fi

requirements=(-r "$package_dir/requirements.txt")
if (( install_demucs )); then requirements=(-r "$package_dir/requirements-demucs.txt"); fi
if (( install_tags )); then requirements+=(-r "$package_dir/requirements-tags.txt"); fi
echo '正在安装运行依赖…'
"$uv" pip install --python "$package_python" "${requirements[@]}"
echo '校验本地模型…'
download "$model_mirror" "$model_sha" "$autob_dir/models/final0.ckpt" 600 "$model_url"
install_catalog() {
    local catalog_dir="$autob_dir/models/clap-catalog" name digest
    mkdir -p "$catalog_dir" || return
    while read -r name digest; do
        download "$catalog_url/$name" "$digest" "$catalog_dir/$name" 1800 || return
    done <<'CLAP_FILES'
config.json 6268f76a067e3104bf9001e97d7dcc0fcfb16f3086cfb478ee72d95900d7fc1d
preprocessor_config.json 9739f58296aa6f9ac18008fd0150fb2649bc554985fbde86d0a4041c882ac753
tokenizer.json dc239041d98de27ffc3975473a1a23e3db4c937b23c138c38bbc66588bd247e5
tokenizer_config.json e2eb445cfdbf4711de620cbdf10478b0423950799e85652d9f28da47066ab86d
special_tokens_map.json 06e405a36dfe4b9604f484f6a1e619af1a7f7d09e34a8555eb0b77b66318067f
merges.txt 1ce1664773c50f3e0cc8842619a93edc4624525b728b188a9e0be33b7726adc5
vocab.json ed19656ea1707df69134c4af35c8ceda2cc9860bf2c3495026153a133670ab5e
pytorch_model.bin 314eb00cce6ad68d25237b8446b659ccdb136ed4672c1bca470f142f72455026
CLAP_FILES
}
if (( install_demucs )); then
    mkdir -p "$autob_dir/models/demucs"
    download "https://dl.fbaipublicfiles.com/demucs/hybrid_transformer/$drum_file" \
        "$drum_sha" "$autob_dir/models/demucs/$drum_file"
fi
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
"$bundle/MacOS/AutoBeat" -E -B - "$temporary/app" "$install_tags" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from autobeat.app import Window
from beat_this.inference import Audio2Beats
import librosa, imageio_ffmpeg
assert imageio_ffmpeg.get_ffmpeg_exe()
if sys.argv[2] == "1":
    from transformers import ClapModel, ClapProcessor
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
if [[ -f "$previous_launcher" && ! -L "$previous_launcher" &&
      "$(head -n 1 "$previous_launcher")" == '# AutoBeat managed Resolve launcher v1' ]]; then
    backup_dir="$(mktemp -d "$autob_dir/previous-launcher.XXXXXX")"
    mv "$previous_launcher" "$backup_dir/"
fi
echo '智能踩点助手基础功能已安装。'
printf '已核对脚本入口 %s\n' "$launcher"
if (( install_tags )); then
    echo '准备音乐标签模型…'
    if install_catalog; then
        echo '音乐标签模型已就绪。'
    else
        echo '音乐标签模型尚未下载完整。踩点功能可用，使用 --tags 重新运行安装可接着下载标签模型。'
    fi
fi
echo '请重启达芬奇，再从「工作区 → 脚本 → 智能踩点助手」打开。'
