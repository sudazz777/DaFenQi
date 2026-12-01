"""Resolve connections, project contexts and timeline-frame rates."""

from __future__ import annotations

import importlib
import os
import sys
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

MODULES = Path("/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/Modules")


class ResolveError(RuntimeError):
    pass


def connect(*, modules=None, required_major=None):
    location = Path(modules or MODULES).expanduser()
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
        raise ResolveError("未连接到达芬奇。请打开 Studio，在「偏好设置 → 系统 → 常规」将外部脚本访问设为 Local。")
    if not app.IsStudio() or (required_major is not None and str(app.GetVersionString()).split(".")[0] != str(required_major)):
        raise ResolveError(f"此工具需要 DaVinci Resolve Studio {required_major or ''}。")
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


def current(app):
    project = app.GetProjectManager().GetCurrentProject()
    timeline = project and project.GetCurrentTimeline()
    if not timeline:
        raise ResolveError("请在达芬奇打开一个工程和一条时间线。")
    return timeline, TimelineRef(project.GetUniqueId(), timeline.GetUniqueId(), project.GetName(), timeline.GetName())


