"""Local FFmpeg decoding, quick beat detection and an on-disk clip cache."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

from dafenqi_shared.resources import model_root, support_root

from .music import beats_per_bar, deduplicate_downbeats, estimate_audio_key

ROOT = support_root("AutoBeat", "AUTOBEAT_HOME")
ENGINE_VERSION = 6
SAMPLE_RATE = 44100
MODEL = "final0.ckpt"
MODEL_SHA256 = "8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"
MAX_CACHE_BYTES = 3 * 1024**3
_active_process = None


def atomic_bytes(path: Path, write):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".pending-", delete=False) as file:
        pending = Path(file.name)
        try:
            write(file)
            file.close()
            pending.replace(path)
        finally:
            pending.unlink(missing_ok=True)


def json_write(path: Path, data):
    atomic_bytes(path, lambda file: file.write(json.dumps(data, ensure_ascii=False, allow_nan=False).encode()))


def offline(event, _args):
    if event in {"socket.connect", "socket.getaddrinfo", "urllib.Request"}:
        raise RuntimeError("音乐分析仅使用本地文件。请先安装所需模型。")


def cancel(_signal, _frame):
    if _active_process is not None and _active_process.poll() is None:
        _active_process.kill()
    raise SystemExit(130)


def cache_dir(spec: dict) -> Path:
    key = json.dumps([ENGINE_VERSION, spec], sort_keys=True, ensure_ascii=False).encode()
    path = ROOT / "cache" / hashlib.sha256(key).hexdigest()
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.utime(path)
    return path


def verify_source(spec: dict):
    raw = Path(spec["path"])
    stat = raw.stat()
    if (stat.st_ino, stat.st_size, stat.st_mtime_ns) != (spec["inode"], spec["size"], spec["mtime_ns"]):
        raise RuntimeError("音乐源文件已经变化，请点击「识别时间线」重新检测。")
    return raw


def ffmpeg_call(args: list[str]):
    import imageio_ffmpeg

    global _active_process
    executable = imageio_ffmpeg.get_ffmpeg_exe()
    with subprocess.Popen([executable, "-nostdin", "-hide_banner", *args],
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) as process:
        _active_process = process
        try:
            _, errors = process.communicate()
        finally:
            _active_process = None
    return process.returncode, errors.decode("utf-8", errors="replace")


def decode(spec: dict, output: Path):
    import soundfile as sf

    source = verify_source(spec)
    start, duration = float(spec["start"]), float(spec["duration"])
    if not 0 <= start or not 0 < duration:
        raise RuntimeError("音乐片段的源时间无效。")
    _, description = ffmpeg_call(["-protocol_whitelist", "file,pipe", "-i", str(source)])
    streams = re.findall(r"^\s*Stream #0:\d+[^\r\n]*?: Audio:", description, re.MULTILINE)
    if len(streams) != 1:
        raise RuntimeError("请选择只有一条嵌入音频流的本地音乐文件，避免分析到错误的源声道。")
    status, error = ffmpeg_call([
        "-loglevel", "error", "-protocol_whitelist", "file,pipe",
        "-ss", f"{start:.9f}", "-i", str(source), "-map", f"0:a:{int(spec['stream'])}",
        "-t", f"{duration:.9f}", "-ac", "2", "-ar", str(SAMPLE_RATE),
        "-c:a", "pcm_s16le", "-y", str(output),
    ])
    if status:
        raise RuntimeError(f"FFmpeg 无法解码音乐。{error.strip()[-350:]}")
    info = sf.info(output)
    if info.samplerate != SAMPLE_RATE or abs(info.frames / SAMPLE_RATE - duration) > 0.05:
        raise RuntimeError("解码后的音乐长度与片段不符，请检查源文件和裁切范围。")


def model_path() -> Path:
    path = model_root(ROOT) / MODEL
    if not path.is_file():
        raise RuntimeError("Beat This! 模型未安装，请运行安装程序。")
    with path.open("rb") as file:
        if hashlib.file_digest(file, "sha256").hexdigest() != MODEL_SHA256:
            raise RuntimeError("Beat This! 模型校验失败，请重新安装。")
    return path


def build_nodes(beats, downbeats, samples, sr):
    import numpy as np

    duration = len(samples) / sr
    beats = np.sort(np.unique(np.asarray(beats, dtype=float)))
    beats = beats[np.isfinite(beats) & (beats >= 0) & (beats < duration)]
    downbeats = np.asarray(downbeats, dtype=float)
    real_intervals = np.diff(beats)
    real_intervals = real_intervals[(real_intervals >= 0.18) & (real_intervals <= 2)]
    bpm = 60.0 / float(np.median(real_intervals)) if real_intervals.size else None
    # Normalize short RMS windows so sensitivity works consistently across track levels.
    power = np.mean(samples * samples, axis=1, dtype=np.float32)
    hop = max(1, sr // 100)
    blocks = np.add.reduceat(power, np.arange(0, len(power), hop))
    energy = np.concatenate(([0.0], np.cumsum(blocks, dtype=np.float64)))
    centers = (beats * sr / hop).astype(int)
    starts = np.maximum(centers - 3, 0)
    ends = np.minimum(centers + 7, len(blocks))
    rms = np.sqrt((energy[ends] - energy[starts]) / ((ends - starts) * hop))
    reference = max(float(np.percentile(rms, 90)), 1e-8) if rms.size else 1.0
    strengths = np.clip(rms / reference, 0, 1)
    return bpm, [
        {"time": float(time), "kind": "downbeat" if np.any(np.abs(downbeats - time) < 0.043) else "beat",
         "strength": float(strength), "manual": False}
        for time, strength in zip(beats, strengths)
    ]


def analyze(spec: dict, folder: Path):
    result_path = folder / f"quick-{MODEL_SHA256[:12]}.json"
    if result_path.is_file():
        return json.loads(result_path.read_text(encoding="utf-8"))
    import numpy as np
    import soundfile as sf
    import torch
    from beat_this.inference import Audio2Beats

    torch.set_num_threads(min(4, os.cpu_count() or 1))
    torch.set_num_interop_threads(1)
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        audio = Path(temp) / "audio.wav"
        decode(spec, audio)
        samples, sr = sf.read(audio, dtype="float32", always_2d=True)
    verify_source(spec)
    if len(samples) < sr // 2:
        raise RuntimeError("至少需要半秒音乐才能检测拍点。")
    mono = np.mean(samples, axis=1, dtype=np.float32)
    if np.max(np.abs(mono)) < 1e-5:
        raise RuntimeError("音乐片段没有足够的可听信号。")
    model = Audio2Beats(checkpoint_path=str(model_path()), device="cpu", dbn=False)
    with torch.inference_mode():
        beats, downbeats = model(mono, sr)
    bpm, nodes = build_nodes(beats, downbeats, samples, sr)
    data = {"bpm": bpm, "nodes": nodes, "beats_per_bar": beats_per_bar(beats, downbeats)}
    try:
        data["music"] = {"key": estimate_audio_key(mono, sr)}
    except (OSError, RuntimeError, ValueError) as exc:
        print(f"Music key unavailable: {ascii(exc)}", file=sys.stderr)
    else:
        json_write(result_path, data)
    return data


def evict(active: Path):
    import shutil

    rows = []
    for folder in active.parent.iterdir():
        if folder.is_dir() and re.fullmatch(r"[0-9a-f]{64}", folder.name):
            size = sum(file.stat().st_size for file in folder.iterdir() if file.is_file())
            rows.append((folder.stat().st_mtime, size, folder))
    use = sum(size for _, size, _ in rows)
    for _, size, folder in sorted(rows):
        if use <= MAX_CACHE_BYTES:
            break
        if folder != active:
            shutil.rmtree(folder)
            use -= size


def run(spec):
    verify_source(spec)
    folder = cache_dir(spec)
    result = analyze(spec, folder)
    clean = deduplicate_downbeats(result["nodes"], result["bpm"], result.get("beats_per_bar"))
    result["nodes"] = clean
    result["model_beats"] = len(clean)
    verify_source(spec)
    evict(folder)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("spec", type=Path)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, cancel)
    sys.addaudithook(offline)
    try:
        result = run(json.loads(args.spec.read_text(encoding="utf-8")))
    except Exception as exc:
        print(json.dumps({"error": str(exc)}), flush=True)
        return 1
    print(json.dumps(result, allow_nan=False), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
