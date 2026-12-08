"""Local FFmpeg decoding, model inference, onset fusion and an on-disk clip cache."""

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

from .catalog import MODEL_DIRECTORY, classify_audio, metadata_genres
from .music import beats_per_bar, deduplicate_downbeats, estimate_audio_key, tagged_genre

ROOT = support_root("AutoBeat", "AUTOBEAT_HOME")
ENGINE_VERSION = 5
SAMPLE_RATE = 44100
MODEL = "final0.ckpt"
MODEL_SHA256 = "8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"
DRUM_CHECKPOINT = "955717e8-8726e21a.th"
DRUM_SHA256 = "8726e21a993978c7ba086d3872e7608d7d5bfca646ca4aca459ffda844faa8b4"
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


def decode(spec: dict, folder: Path):
    import numpy as np
    import soundfile as sf

    source = verify_source(spec)
    output = folder / "audio.wav"
    waveform = folder / "waveform.npz"
    if output.is_file() and waveform.is_file():
        return output, waveform
    start, duration = float(spec["start"]), float(spec["duration"])
    if not 0 <= start or not 0 < duration:
        raise RuntimeError("音乐片段的源时间无效。")
    _, description = ffmpeg_call(["-protocol_whitelist", "file,pipe", "-i", str(source)])
    streams = re.findall(r"^\s*Stream #0:\d+[^\r\n]*?: Audio:", description, re.MULTILINE)
    if len(streams) != 1:
        raise RuntimeError("请选择只有一条嵌入音频流的本地音乐文件，避免分析到错误的源声道。")
    fd, name = tempfile.mkstemp(dir=folder, suffix=".wav")
    os.close(fd)
    pending = Path(name)
    try:
        status, error = ffmpeg_call([
            "-loglevel", "error", "-protocol_whitelist", "file,pipe",
            "-ss", f"{start:.9f}", "-i", str(source), "-map", f"0:a:{int(spec['stream'])}",
            "-t", f"{duration:.9f}", "-ac", "2", "-ar", str(SAMPLE_RATE),
            "-c:a", "pcm_s16le", "-y", str(pending),
        ])
        if status:
            raise RuntimeError(f"FFmpeg 无法解码音乐。{error.strip()[-350:]}")
        info = sf.info(pending)
        if info.samplerate != SAMPLE_RATE or abs(info.frames / SAMPLE_RATE - duration) > 0.05:
            raise RuntimeError("解码后的音乐长度与片段不符，请检查源文件和裁切范围。")
        stride = max(1, (info.frames + 65535) // 65536)
        step = max(1, 262144 // stride) * stride
        mins, maxs = [], []
        with sf.SoundFile(pending) as audio:
            while len(values := audio.read(step, dtype="float32", always_2d=True)):
                padding = -len(values) % stride
                if padding:
                    values = np.pad(values, ((0, padding), (0, 0)), mode="edge")
                bins = values.reshape(-1, stride, 2)
                mins.append(bins.min(axis=(1, 2)))
                maxs.append(bins.max(axis=(1, 2)))
        if not mins:
            raise RuntimeError("音乐片段没有可播放的采样。")
        times = (np.arange(sum(len(chunk) for chunk in mins)) * stride + stride / 2) / SAMPLE_RATE
        pending.replace(output)
        atomic_bytes(waveform, lambda file: np.savez_compressed(
            file, time=times, minimum=np.concatenate(mins), maximum=np.concatenate(maxs)))
        verify_source(spec)
        return output, waveform
    finally:
        pending.unlink(missing_ok=True)


def model_path() -> Path:
    path = model_root(ROOT) / MODEL
    if not path.is_file():
        raise RuntimeError("Beat This! 模型未安装，请运行安装程序。")
    with path.open("rb") as file:
        if hashlib.file_digest(file, "sha256").hexdigest() != MODEL_SHA256:
            raise RuntimeError("Beat This! 模型校验失败，请重新安装。")
    return path


def separate_drums(samples, sample_rate):
    import torch
    from demucs.apply import apply_model
    from demucs.states import load_model

    root = model_root(ROOT) / "demucs"
    weights = root / DRUM_CHECKPOINT
    if not weights.is_file():
        raise RuntimeError("未安装高精度模式的 Demucs 鼓声模型。")
    with weights.open("rb") as file:
        if hashlib.file_digest(file, "sha256").hexdigest() != DRUM_SHA256:
            raise RuntimeError("Demucs 模型校验失败。")
    # This release stores model classes alongside the weights. Only load the pinned official file.
    model = load_model(torch.load(weights, map_location="cpu", weights_only=False)).eval()
    if model.samplerate != sample_rate:
        raise RuntimeError("鼓声模型采样率与预览音频不匹配。")
    mixed = torch.from_numpy(samples.T.copy())
    mono = mixed.mean(0)
    mean = mono.mean()
    std = mono.std().clamp_min(1e-7)
    with torch.inference_mode():
        sources = apply_model(model, ((mixed - mean) / std)[None], device="cpu",
                              shifts=0, split=True, overlap=0.25, progress=False)
        return ((sources[0, model.sources.index("drums")].mean(0) * std) + mean).numpy()


def normalize(values):
    import numpy as np

    positive = values[values > 0]
    if not positive.size:
        return np.zeros_like(values)
    scale = max(float(np.percentile(positive, 95)), 1e-8)
    return np.clip(values / scale, 0, 1.6)


def onsets(mono, drum, sr):
    import librosa
    import numpy as np
    from scipy.signal import butter, find_peaks, sosfiltfilt

    hop = 220
    flux = librosa.onset.onset_strength(y=mono, sr=sr, hop_length=hop, n_fft=1024, center=True)
    flux = normalize(flux)
    broad = find_peaks(flux, height=0.22, prominence=0.20, distance=13)[0]
    low = sosfiltfilt(butter(3, [34, 148], "bandpass", fs=sr, output="sos"), drum).astype(np.float32)
    length = len(low) - len(low) % hop
    if length < hop * 6:
        return [], []
    low_energy = np.sqrt(np.mean(low[:length].reshape(-1, hop) ** 2, axis=1))
    main_energy = np.sqrt(np.mean(drum[:length].reshape(-1, hop) ** 2, axis=1))
    typical_low = max(float(np.percentile(low_energy, 92)), 1e-5)
    rise = np.maximum(0, np.diff(low_energy, prepend=low_energy[0]))
    low_change = np.clip(rise / (typical_low * 0.17), 0, 1.6)
    ratio = low_energy / (main_energy + 1e-6)
    band_score = low_change * np.clip(ratio * 1.4, 0.0, 1.0) * np.clip(low_energy / (typical_low * 0.45), 0, 1)
    low_peaks = find_peaks(band_score, height=0.19, prominence=0.14, distance=17)[0]

    def sharp_time(index, scores):
        first = max(0, index - 3)
        floor = scores[index] * 0.28
        while first < index and scores[first] < floor:
            first += 1
        return float(first * hop / sr)

    transients = [(sharp_time(int(i), flux), min(1.0, float(flux[i]))) for i in broad]
    kicks = [(sharp_time(int(i), band_score), min(1.0, float(band_score[i]))) for i in low_peaks]
    return transients, kicks


def build_nodes(beats, downbeats, transients, kicks, samples, sr, duration):
    import numpy as np

    beats = np.sort(np.unique(np.asarray(beats, dtype=float)))
    beats = beats[np.isfinite(beats) & (beats >= 0) & (beats < duration)]
    downbeats = np.asarray(downbeats, dtype=float)
    real_intervals = np.diff(beats)
    real_intervals = real_intervals[(real_intervals >= 0.18) & (real_intervals <= 2)]
    bpm = 60.0 / float(np.median(real_intervals)) if real_intervals.size else None
    point_times = np.asarray([time for time, strength in transients if strength >= 0.55])
    nodes = []

    def add(time, kind, strength):
        if 0 <= time < duration:
            nodes.append({"id": len(nodes) + 1, "time": float(time), "kind": kind,
                          "strength": float(strength), "manual": False})

    def snap(time):
        position = int(np.searchsorted(point_times, time))
        relevant = point_times[max(0, position - 1):position + 1]
        if len(relevant):
            best = relevant[np.argmin(np.abs(relevant - time))]
            if abs(best - time) <= 0.032:
                return float(best)
        return time

    avg = np.mean(samples * samples, axis=1, dtype=np.float32)
    block = max(1, sr // 100)
    energy = np.cumsum(np.add.reduceat(avg, np.arange(0, len(avg), block)), dtype=np.float64)
    energy = np.pad(energy, (1, 0))
    for index, time in enumerate(beats):
        bar = bool(np.any(np.abs(downbeats - time) < 0.043))
        add(snap(time), "downbeat" if bar else "beat", 1)
        if bar and index >= 4 and index + 4 < len(beats):
            before, center, after = (min(len(energy) - 1, int(beats[i] * sr / block))
                                      for i in (index - 4, index, index + 4))
            past = (energy[center] - energy[before]) / max(1, center - before)
            future = (energy[after] - energy[center]) / max(1, after - center)
            tempo_before = np.median(np.diff(beats[index - 4:index + 1]))
            tempo_after = np.median(np.diff(beats[index:index + 5]))
            if max(past, future) > 0.006 * block and (max(past, future) > 3.4 * max(min(past, future), 1e-7)
                    or abs(tempo_after - tempo_before) > 0.15 * max(tempo_before, tempo_after)):
                add(snap(time), "turn", 0.9)
    anchors = np.sort(np.concatenate((beats, [time for time, _ in kicks])))
    for time, strength in transients:
        idx = int(np.searchsorted(anchors, time))
        nearest = anchors[max(0, idx - 1):idx + 1]
        if not len(nearest) or np.min(np.abs(nearest - time)) >= 0.040:
            add(time, "transient", strength)
    for time, strength in kicks:
        add(time, "kick", strength)
    return bpm, len(beats), sorted(nodes, key=lambda node: node["time"])


def music_profile(mono, sr, source: Path, folder: Path):
    path = folder / "music-profile.json"
    if path.is_file():
        return json.loads(path.read_text(encoding="utf-8"))
    _, description = ffmpeg_call(["-protocol_whitelist", "file,pipe", "-i", str(source)])
    profile = {"key": estimate_audio_key(mono, sr), "genre": tagged_genre(description)}
    json_write(path, profile)
    return profile


def analyze(audio: Path, folder: Path, mode: str, source: Path):
    model_version = MODEL_SHA256[:12] + (DRUM_SHA256[:12] if mode == "high" else "")
    result_path = folder / f"{mode}-{model_version}.json"
    if result_path.is_file():
        return json.loads(result_path.read_text(encoding="utf-8"))
    import numpy as np
    import soundfile as sf
    import torch
    from beat_this.inference import Audio2Beats

    torch.set_num_threads(min(4, os.cpu_count() or 1))
    torch.set_num_interop_threads(1)
    samples, sr = sf.read(audio, dtype="float32", always_2d=True)
    if len(samples) < sr // 2:
        raise RuntimeError("至少需要半秒音乐才能检测拍点。")
    mono = np.mean(samples, axis=1, dtype=np.float32)
    if np.max(np.abs(mono)) < 1e-5:
        raise RuntimeError("音乐片段没有足够的可听信号。")
    model = Audio2Beats(checkpoint_path=str(model_path()), device="cpu", dbn=False)
    with torch.inference_mode():
        beats, downbeats = model(mono, sr)
    transients, kicks = [], []
    if mode != "quick":
        drum = separate_drums(samples, sr) if mode == "high" else mono
        transients, kicks = onsets(mono, drum, sr)
    bpm, count, nodes = build_nodes(beats, downbeats, transients, kicks, samples, sr, len(mono) / sr)
    data = {"bpm": bpm, "nodes": nodes, "model_beats": count, "beats_per_bar": beats_per_bar(beats, downbeats)}
    try:
        data["music"] = music_profile(mono, sr, source, folder)
    except (OSError, RuntimeError, ValueError) as exc:
        print(f"Music profile unavailable: {ascii(exc)}", file=sys.stderr)
    else:
        json_write(result_path, data)
    return data


def music_catalog(audio: Path, folder: Path, file_genre: str):
    cache = folder / "catalog-tags-v1.json"
    model_path = model_root(ROOT) / MODEL_DIRECTORY
    weights = model_path / "pytorch_model.bin"
    source_tags = metadata_genres(file_genre)
    if not weights.is_file():
        return {"catalog_tags": {"genre": source_tags}, "catalog_status": "missing"}
    model_stat = weights.stat()
    model_version = [model_stat.st_size, model_stat.st_mtime_ns]
    if cache.is_file():
        saved = json.loads(cache.read_text(encoding="utf-8"))
        if saved.get("model_version") == model_version:
            return {"catalog_tags": saved["tags"], "catalog_status": "ready"}
    try:
        tags = classify_audio(audio, model_path)
    except (ImportError, OSError, RuntimeError, TypeError, ValueError) as exc:
        print(f"Music tags unavailable: {ascii(exc)}", file=sys.stderr)
        return {"catalog_tags": {"genre": source_tags}, "catalog_status": "failed"}
    tags["genre"] = list(dict.fromkeys(source_tags + tags.get("genre", [])))[:3]
    json_write(cache, {"model_version": model_version, "tags": tags})
    return {"catalog_tags": tags, "catalog_status": "ready"}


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


def run(spec, mode):
    folder = cache_dir(spec)
    audio, waveform = decode(spec, folder)
    result = {"audio": str(audio), "waveform": str(waveform)}
    if mode != "waveform":
        result.update(analyze(audio, folder, mode, Path(spec["path"])))
        clean = deduplicate_downbeats(result["nodes"], result["bpm"], result.get("beats_per_bar"))
        result["nodes"] = [{**node, "id": index} for index, node in enumerate(clean, 1)]
        result["model_beats"] = sum(node["kind"] in ("beat", "downbeat") for node in result["nodes"])
        if mode == "quick":
            result["catalog_status"] = "quick"
        else:
            result.update(music_catalog(audio, folder, result.get("music", {}).get("genre", "")))
    verify_source(spec)
    evict(folder)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("waveform", "quick", "smart", "high"))
    parser.add_argument("spec", type=Path)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, cancel)
    sys.addaudithook(offline)
    try:
        result = run(json.loads(args.spec.read_text(encoding="utf-8")), args.mode)
    except Exception as exc:
        print(json.dumps({"error": str(exc)}), flush=True)
        return 1
    print(json.dumps(result, allow_nan=False), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
