"""Read Resolve clip geometry and apply verified, reversible clip marker changes."""

from __future__ import annotations

import importlib
import math
import os
import sys
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from typing import Iterable

MODULES = Path("/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules")
COLOR_NAMES = (
    "Blue", "Cyan", "Green", "Yellow", "Red", "Pink", "Purple", "Fuchsia",
    "Rose", "Lavender", "Sky", "Mint", "Lemon", "Sand", "Cocoa", "Cream",
)
KIND_LABELS = {"downbeat": "小节重拍", "kick": "低频鼓点", "beat": "普通节拍", "transient": "辅助瞬态", "turn": "节奏转折"}
DEFAULT_COLORS = {"downbeat": "Red", "kick": "Cyan", "beat": "Blue", "transient": "Fuchsia", "turn": "Yellow"}
PRIORITY = {"transient": 1, "beat": 2, "kick": 3, "downbeat": 4, "turn": 5}
TAG = "AutoBeatPY:v1"
NOTE = "AutoBeat 智能踩点助手"


class ResolveError(RuntimeError):
    pass


def connect():
    location = Path(os.environ.get("AUTOBEAT_RESOLVE_MODULES", str(MODULES))).expanduser()
    if not (location / "DaVinciResolveScript.py").is_file():
        raise ResolveError("找不到达芬奇官方 Python 脚本模块。请确认已安装 DaVinci Resolve Studio。")
    if str(location) not in sys.path:
        sys.path.insert(0, str(location))
    try:
        scripting = importlib.import_module("DaVinciResolveScript")
        app = scripting.scriptapp("Resolve")
    except (ImportError, OSError) as exc:
        raise ResolveError(f"无法加载达芬奇 Python 脚本接口。{exc}") from exc
    if not app:
        raise ResolveError("未连接到达芬奇。请打开 Studio，在「偏好设置 → 系统 → 常规」将外部脚本访问设为 Local，再点击「识别时间线」。")
    if not app.IsStudio() or str(app.GetVersionString()).split(".")[0] != "21":
        raise ResolveError("此版本适用于 DaVinci Resolve Studio 21。")
    return app


def rate(value: object) -> Fraction:
    text = str(value).strip().split()[0]
    ntcs = {"23.976": Fraction(24000, 1001), "23.98": Fraction(24000, 1001),
            "29.97": Fraction(30000, 1001), "47.952": Fraction(48000, 1001),
            "59.94": Fraction(60000, 1001), "119.88": Fraction(120000, 1001)}
    result = ntcs[text] if text in ntcs else Fraction(text)
    if result <= 0:
        raise ResolveError("无法读取时间线帧率。")
    return result


@dataclass(frozen=True)
class TimelineRef:
    project_id: str
    timeline_id: str
    project: str
    timeline: str


@dataclass(frozen=True)
class ClipRef:
    timeline: TimelineRef
    track: int
    clip_id: str
    media_id: str
    name: str
    path: str
    inode: int
    size: int
    mtime_ns: int
    timeline_start: float
    duration_frames: float
    source_start: float
    source_end: float
    marker_start: float
    fps: Fraction
    stream: int

    @property
    def duration(self) -> float:
        return self.duration_frames / float(self.fps)

    def frame(self, seconds: float) -> int | None:
        """Map an offset from the audible clip start to a source-relative marker frame."""
        if not math.isfinite(seconds) or not 0 <= seconds < self.duration:
            return None
        frame = math.floor(self.marker_start + seconds * float(self.fps) + 0.5)
        return frame if self.contains(frame) else None

    def contains(self, frame: float) -> bool:
        return self.marker_start - 1e-6 <= frame < self.marker_start + self.duration_frames - 1e-6


def _items(value):
    return value.values() if isinstance(value, dict) else (value or ())


def current(app):
    project = app.GetProjectManager().GetCurrentProject()
    timeline = project and project.GetCurrentTimeline()
    if not timeline:
        raise ResolveError("请在达芬奇打开一个工程和一条时间线。")
    return timeline, TimelineRef(project.GetUniqueId(), timeline.GetUniqueId(), project.GetName(), timeline.GetName())


def resolve_clip(app, expected: TimelineRef, track: int, clip_id: str):
    timeline, actual = current(app)
    if (actual.project_id, actual.timeline_id) != (expected.project_id, expected.timeline_id):
        raise ResolveError("当前工程或时间线已改变，请重新选中音乐并点击「识别时间线」。")
    items = [item for item in _items(timeline.GetItemListInTrack("audio", track)) if item.GetUniqueId() == clip_id]
    if len(items) != 1:
        raise ResolveError("音乐片段已移动、删除或更换轨道，请重新选中音乐并点击「识别时间线」。")
    item = items[0]
    media = item.GetMediaPoolItem()
    path = media and media.GetClipProperty("File Path")
    if not isinstance(path, str) or not Path(path).is_file():
        raise ResolveError("找不到片段对应的本地源文件。请先重新链接媒体。")
    source = Path(path).resolve(strict=True)
    stat = source.stat()
    fps = rate(timeline.GetSetting("timelineFrameRate"))
    left, duration = float(item.GetLeftOffset(True)), float(item.GetDuration(True))
    try:
        source_start, source_end = float(item.GetSourceStartTime()), float(item.GetSourceEndTime())
        speed = item.GetSpeed() or {}
    except (AttributeError, TypeError, ValueError) as exc:
        raise ResolveError("当前 Resolve 版本无法读取用于帧号校验的源时间或速度，请使用 Studio 21.2。") from exc
    if (not math.isclose(float(speed.get("Percentage", 0)), 100, abs_tol=1e-4)
            or speed.get("Reverse") or speed.get("ReverseSpeed")
            or not all(math.isfinite(v) for v in (left, duration, source_start, source_end))
            or duration <= 0 or source_start < 0
            or abs(source_start * float(fps) - left) > 0.51
            or abs((source_end - source_start) * float(fps) - duration) > 0.51):
        raise ResolveError("无法确认这段音乐的源帧映射。请选择原速、正向播放的音乐片段。")
    reference = ClipRef(actual, track, clip_id, media.GetUniqueId(), item.GetName(), str(source),
                        stat.st_ino, stat.st_size, stat.st_mtime_ns, float(item.GetStart(True)),
                        duration, source_start, source_end, left, fps, 0)
    return item, reference


def detection_clip(app, *, allow_empty=False):
    timeline, ref = current(app)
    selected = []
    for item in _items(timeline.GetSelectedClips()):
        track = item.GetTrackTypeAndIndex()
        if track and track[0] == "audio":
            selected.append((int(track[1]), item.GetUniqueId()))
    if len(selected) > 1:
        raise ResolveError("请在达芬奇时间线中只选中一段音乐。")
    if not selected:
        if allow_empty:
            return ref, None, ""
        raise ResolveError("请在达芬奇时间线中选中一段音乐。")
    track, clip_id = selected[0]
    _, target = resolve_clip(app, ref, track, clip_id)
    return ref, target, timeline.GetTrackName("audio", track) or ""


@dataclass(frozen=True)
class Marker:
    color: str
    name: str
    note: str
    duration: float
    custom: str

    def owned(self, frame: float) -> bool:
        if not float(frame).is_integer():
            return False
        return self.note == NOTE and any(
            self.custom == f"{TAG}:{int(frame)}:{kind}" for kind in KIND_LABELS
        )


def marker_snapshot(item) -> dict[float, Marker]:
    return {
        float(frame): Marker(value["color"], value.get("name") or "", value.get("note") or "",
                             float(value.get("duration", 1)), value.get("customData") or "")
        for frame, value in (item.GetMarkers() or {}).items()
    }


def nodes_by_frame(reference: ClipRef, nodes: Iterable[dict]) -> dict[int, dict]:
    chosen: dict[int, dict] = {}
    for node in nodes:
        kind = node["kind"]
        frame = reference.frame(float(node["time"]))
        if frame is None or kind not in KIND_LABELS:
            continue
        other = chosen.get(frame)
        rank = bool(node.get("manual")), PRIORITY[kind], float(node.get("strength", 0))
        if other and rank <= (bool(other.get("manual")), PRIORITY[other["kind"]], float(other.get("strength", 0))):
            continue
        chosen[frame] = node
    return chosen


def planned_markers(reference: ClipRef, nodes: Iterable[dict], colors: dict[str, str]) -> dict[float, Marker]:
    result = {}
    for frame, node in nodes_by_frame(reference, nodes).items():
        kind = node["kind"]
        color = colors[kind]
        if color not in COLOR_NAMES:
            raise ResolveError("标记颜色不受达芬奇支持。")
        result[float(frame)] = Marker(color, KIND_LABELS[kind], NOTE, 1, f"{TAG}:{frame}:{kind}")
    return result


def _set_marker(item, frame: float, old: Marker | None, new: Marker | None):
    if old:
        if item.GetMarkerCustomData(int(frame)) != old.custom:
            raise ResolveError(f"第 {int(frame)} 帧的标记已被其他操作修改。")
        if not item.DeleteMarkerAtFrame(int(frame)):
            raise ResolveError(f"无法清除第 {int(frame)} 帧的旧标记。")
    if new and not item.AddMarker(int(frame), new.color, new.name, new.note, int(new.duration), new.custom):
        raise ResolveError(f"无法写入第 {int(frame)} 帧的片段标记。")


@dataclass(frozen=True)
class Transaction:
    reference: ClipRef
    before: dict[float, Marker | None]
    after: dict[float, Marker | None]


def _apply(item, before, after):
    if not before:
        return
    snapshot = marker_snapshot(item)
    if any(snapshot.get(frame) != previous for frame, previous in before.items()):
        raise ResolveError("片段标记刚刚变化，请再执行一次。")
    touched = []
    try:
        for frame, previous in before.items():
            touched.append(frame)
            _set_marker(item, frame, previous, after[frame])
        expected = {frame: mark for frame, mark in snapshot.items() if frame not in after}
        expected.update((frame, mark) for frame, mark in after.items() if mark is not None)
        if marker_snapshot(item) != expected:
            raise ResolveError("达芬奇回读的标记与计划不符。")
    except Exception as exc:
        for frame in reversed(touched):
            actual = marker_snapshot(item).get(frame)
            previous = before[frame]
            if actual != previous and (actual == after[frame] or actual is None):
                _set_marker(item, frame, actual, previous)
        restored = marker_snapshot(item)
        if any(restored.get(frame) != before[frame] for frame in touched):
            raise ResolveError("标记操作未全部完成，部分帧被其他操作修改，请检查片段标记。") from exc
        raise


def edit_markers(app, reference: ClipRef, operation: str, nodes=(), colors=None, undo: Transaction | None = None):
    item, actual = resolve_clip(app, reference.timeline, reference.track, reference.clip_id)
    if actual != reference:
        raise ResolveError("片段的媒体、位置或时间映射已改变，请点击「识别时间线」重新检测。")
    if operation == "undo":
        if undo is None or undo.reference != reference:
            raise ResolveError("当前片段没有可撤销的本次操作。")
        _apply(item, undo.after, undo.before)
        return None, "已撤销上一次标记操作。"
    if operation not in {"generate", "update", "clear"}:
        raise ValueError(operation)
    present = marker_snapshot(item)
    desired = {} if operation == "clear" else planned_markers(reference, nodes, colors or DEFAULT_COLORS)
    if operation != "clear" and not desired:
        raise ResolveError("预览中没有可生成的节拍。")
    changed: dict[float, Marker | None] = {}
    if operation in {"update", "clear"}:
        for frame, mark in present.items():
            if reference.contains(frame) and mark.owned(frame):
                changed[frame] = desired.get(frame)
    protected = 0
    for frame, mark in desired.items():
        if frame not in present or frame in changed:
            changed[frame] = mark
        elif not present[frame].owned(frame):
            protected += 1
    after = {frame: mark for frame, mark in changed.items() if present.get(frame) != mark}
    before = {frame: present.get(frame) for frame in after}
    _apply(item, before, after)
    added = sum(before[frame] is None for frame in after)
    removed = sum(mark is None for mark in after.values())
    updated = len(after) - added - removed
    message = f"已核对片段标记 · 新增 {added} · 更新 {updated} · 清除 {removed}"
    if protected:
        message += f" · 保留 {protected} 个冲突的人工标记"
    return (Transaction(reference, before, after) if after else None), message
