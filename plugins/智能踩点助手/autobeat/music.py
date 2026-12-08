"""Estimate tonal and rhythmic search descriptors from the selected audio."""

from __future__ import annotations

import re

# Krumhansl–Kessler profiles in C, transposed below to score all 24 keys.
MAJOR_PROFILE = (6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88)
MINOR_PROFILE = (6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17)
MAJOR_NOTES = ("C", "D♭", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B")
MINOR_NOTES = ("C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "G♯", "A", "B♭", "B")


def beats_per_bar(beats, downbeats):
    import numpy as np

    beats = np.sort(np.unique(beats))
    downbeats = np.sort(np.unique(downbeats))
    if len(beats) < 2 or len(downbeats) < 4:
        return None
    after = np.searchsorted(beats, downbeats).clip(1, len(beats) - 1)
    before = after - 1
    nearest = np.where(abs(beats[before] - downbeats) <= abs(beats[after] - downbeats), before, after)
    aligned = abs(beats[nearest] - downbeats) <= 0.065
    bars = np.diff(nearest)[aligned[:-1] & aligned[1:]]
    if len(bars) < 3:
        return None
    counts, totals = np.unique(bars, return_counts=True)
    winner = int(totals.argmax())
    if 2 <= counts[winner] <= 12 and totals[winner] >= 0.75 * (len(downbeats) - 1):
        return int(counts[winner])
    return None


def deduplicate_downbeats(nodes, bpm, meter):
    """Keep one automatic downbeat per close cluster, weighted by the neighboring bars."""
    gap = min(0.30, 0.60 * 60.0 / bpm) if bpm and bpm > 0 else 0.12
    times = sorted({node["time"] for node in nodes if node["kind"] == "downbeat" and not node.get("manual")})
    clusters = []
    for time in times:
        if clusters and time - clusters[-1][0] < gap:
            clusters[-1].append(time)
        else:
            clusters.append([time])

    bar = 60.0 * meter / bpm if bpm and bpm > 0 and meter and meter > 1 else None
    dropped = set()
    for index, cluster in enumerate(clusters):
        if len(cluster) == 1:
            continue
        neighbors = clusters[max(0, index - 1):index] + clusters[index + 1:index + 2]
        anchors = [group[0] for group in neighbors if len(group) == 1]

        def timing_error(time):
            if bar is None:
                return 0.0
            distances = [abs(time - anchor) for anchor in anchors]
            return round(sum(abs(distance - max(1, round(distance / bar)) * bar)
                             for distance in distances), 9)

        keep = min(cluster, key=timing_error)
        dropped.update(time for time in cluster if time != keep)
    return [node for node in nodes if node.get("manual") or node["kind"] not in ("downbeat", "turn")
            or node["time"] not in dropped]


def tagged_genre(probe: str) -> str:
    match = re.search(r"^[ \t]+genre[ \t]*:[ \t]*(.+)$", probe, flags=re.IGNORECASE | re.MULTILINE)
    if not match:
        return ""
    genre = " ".join("".join(char for char in match[1] if char.isprintable()).split())[:64]
    if genre.casefold() in {"other", "unknown", "none", "未分类", "未知", "其他"} or genre.isdecimal():
        return ""
    return genre


def estimate_key(chroma_groups):
    import numpy as np

    if not chroma_groups:
        return None
    global_chroma = np.mean(chroma_groups, axis=0)
    if np.count_nonzero(global_chroma > 0.30 * global_chroma.max()) < 3:
        return None
    profiles = np.array([np.roll(profile, index)
                         for profile in (MAJOR_PROFILE, MINOR_PROFILE) for index in range(12)])
    profiles -= profiles.mean(axis=1, keepdims=True)
    profiles /= np.linalg.norm(profiles, axis=1, keepdims=True)

    def correlations(chroma):
        centered = chroma - chroma.mean()
        return profiles @ centered / max(np.linalg.norm(centered), 1e-9)

    scores = correlations(global_chroma)
    runner_up, winner = scores.argsort()[-2:]
    if scores[winner] < 0.63 or scores[winner] - scores[runner_up] < 0.055:
        return None
    votes = sum(correlations(group).argmax() == winner for group in chroma_groups)
    if votes < 0.60 * len(chroma_groups):
        return None
    notes, mode = (MAJOR_NOTES, "major") if winner < 12 else (MINOR_NOTES, "minor")
    return f"{notes[winner % 12]} {mode}"


def estimate_audio_key(mono, sr):
    """Use at most six short windows to bound extra work on long tracks."""
    import librosa
    import numpy as np
    from scipy.signal import resample_poly

    fft_size, hop = 4096, 512
    window = min(sr * 6, len(mono))
    count = min(6, len(mono) // window) if window else 0
    reduced_sr = sr / 3
    chroma_groups = []
    for start in np.linspace(0, len(mono) - window, count, dtype=int):
        sample = resample_poly(mono[start:start + window], 1, 3)
        if len(sample) < fft_size:
            continue
        magnitude = np.abs(librosa.stft(sample, n_fft=fft_size, hop_length=hop, center=False))
        power = magnitude ** 2
        energy = power.sum(axis=0)
        active = energy > max(1e-4, np.percentile(energy, 95) * 0.01)
        if np.count_nonzero(active) < 10:
            continue
        harmonic, _ = librosa.decompose.hpss(magnitude, margin=(2.0, 1.0))
        harmonic = harmonic[:, active]
        harmonic_power = harmonic ** 2
        enough_harmony = harmonic_power.sum(axis=0) > 0.25 * energy[active]
        if np.count_nonzero(enough_harmony) >= 15:
            chroma = librosa.feature.chroma_stft(S=harmonic_power[:, enough_harmony], sr=reduced_sr,
                                                n_fft=fft_size, tuning=0.0, norm=1)
            chroma_groups.append(chroma.mean(axis=1))

    return estimate_key(chroma_groups)
