"""Save and apply native DaVinci Resolve subtitle-track styles."""

from dataclasses import dataclass
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory
from typing import Optional
from uuid import uuid4
from xml.etree import ElementTree as ET
from zipfile import ZipFile
import json
import os
import re
import struct
import sys


WINDOW_ID = "com.srt-subtitle-style-presets.panel"
LIMIT = 10
STYLE_KEY = "EffectFiltersBA".encode("utf-16-be")
STYLE_FIELD = struct.pack(">I", len(STYLE_KEY)) + STYLE_KEY


@dataclass(frozen=True)
class Preset:
    name: str
    style: Optional[bytes]


def library_path():
    if sys.platform == "darwin":
        root = Path.home() / "Library" / "Application Support"
    elif sys.platform == "win32":
        root = Path(os.environ.get("APPDATA") or (Path.home() / "AppData" / "Roaming"))
    else:
        root = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config"))
    return root / "Blackmagic Design" / "DaVinci Resolve" / "SRT Subtitle Style Presets" / "styles.json"


def load_presets(path):
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
        records = payload["presets"]
        if payload["version"] != 1 or not isinstance(records, list) or len(records) > LIMIT:
            raise ValueError("Invalid preset list")
        result = []
        for record in records:
            name = record["name"]
            style = record["style"]
            if not isinstance(name, str) or not name.strip():
                raise ValueError("Invalid preset name")
            result.append(Preset(name, bytes.fromhex(style) if style is not None else None))
        return result
    except FileNotFoundError:
        return []
    except (KeyError, TypeError, ValueError, UnicodeError) as error:
        raise ValueError("无法读取本机保存的字幕样式。") from error


def store_preset(path, presets, index, preset):
    name = preset.name.strip()
    if not name:
        raise ValueError("请输入样式名称。")
    if any(other != index and item.name.casefold() == name.casefold() for other, item in enumerate(presets)):
        raise ValueError("已有同名样式，请输入另一个名称。")
    if index == len(presets) == LIMIT:
        raise ValueError("已保存 10 个样式。可选择一个预设并替换它。")
    updated = list(presets)
    updated[index:index + 1] = [Preset(name, preset.style)]
    payload = {"version": 1, "presets": [{"name": item.name, "style": item.style.hex() if item.style is not None else None}
                                       for item in updated]}
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, prefix="styles-", delete=False) as file:
            temporary = Path(file.name)
            json.dump(payload, file, ensure_ascii=False)
        temporary.replace(path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return updated


def style_field(blob):
    start = blob.find(STYLE_FIELD)
    if start < 0:
        return None
    header = start + len(STYLE_FIELD)
    payload = header + 9
    if start < 8 or len(blob) < payload or blob[header:header + 5] != b"\0\0\0\x0c\0":
        raise ValueError("Resolve 归档的字幕样式字段无法读取。")
    end = payload + struct.unpack_from(">I", blob, header + 5)[0]
    if end > len(blob):
        raise ValueError("Resolve 归档的字幕样式字段不完整。")
    return start, payload, end


def track_style(blob):
    field = style_field(blob)
    return blob[field[1]:field[2]] if field else None


def with_track_style(blob, style):
    field = style_field(blob)
    if field is None and style is None:
        return blob
    blob = blob or struct.pack(">II", 1, 0)
    if len(blob) < 8:
        raise ValueError("无法写入 Resolve 字幕轨样式。")
    start, _, end = field or (len(blob), len(blob), len(blob))
    replacement = b"" if style is None else STYLE_FIELD + struct.pack(">IBI", 12, 0, len(style)) + style
    count = struct.unpack_from(">I", blob, 4)[0] + (style is not None) - (field is not None)
    return blob[:4] + struct.pack(">I", count) + blob[8:start] + replacement + blob[end:]


def archive_track(archive, index):
    paths = [name for name in archive.namelist() if name.startswith("SeqContainer/") and name.endswith(".xml")]
    if len(paths) != 1:
        raise ValueError("无法在这份 Resolve 时间线归档中定位字幕轨。")
    path, = paths
    data = archive.read(path)
    # Normalize C++-qualified tags for inspection only. The original archive
    # bytes are retained when applying a style.
    xml_data = re.sub(rb"(</?)([A-Za-z_][\w.-]*(?:::[A-Za-z_][\w.-]*)+)(?=[\s/>])",
                      lambda match: match[1] + match[2].replace(b"::", b"__"), data)
    root = ET.fromstring(xml_data)
    tracks = root.findall("SubtitleTrackVec/Element/Sm2TiTrack")
    if not 1 <= index <= len(tracks):
        raise ValueError("归档中找不到所选字幕轨。")
    track = tracks[index - 1]
    return path, data, track.attrib["DbId"], bytes.fromhex(track.findtext("FieldsBlob") or "")


def export_timeline(resolve_app, timeline, path):
    if not timeline.Export(str(path), resolve_app.EXPORT_DRT, resolve_app.EXPORT_NONE):
        raise ValueError("Resolve 无法读取所选时间线的字幕样式。")


def capture_style(resolve_app, timeline, index):
    with TemporaryDirectory(prefix="resolve-capture-subtitle-style-") as directory:
        path = Path(directory) / "source.drt"
        export_timeline(resolve_app, timeline, path)
        with ZipFile(path) as archive:
            return track_style(archive_track(archive, index)[3])


def write_styled_archive(source, target, index, style):
    with ZipFile(source) as original, ZipFile(target, "w") as result:
        path, data, track_id, blob = archive_track(original, index)
        fields = with_track_style(blob, style)
        if fields != blob:
            track_header = rb'<Sm2TiTrack\s+DbId="' + re.escape(track_id.encode("ascii")) + rb'"\s*>\s*'
            pattern = rb"(" + track_header + rb")(?:<FieldsBlob>[^<]*</FieldsBlob>|<FieldsBlob\s*/>)"
            data, count = re.subn(pattern, lambda match: match[1] + b"<FieldsBlob>" + fields.hex().encode("ascii")
                                  + b"</FieldsBlob>", data, count=1)
            if count != 1:
                raise ValueError("无法在 Resolve 归档中写入所选字幕轨的样式。")
        for entry in original.infolist():
            result.writestr(entry, data if entry.filename == path else original.read(entry))


def style_signature(style):
    if style is None:
        return None
    if len(style) >= 13 and style[8:13] == b"\x81\x28\xb5\x2f\xfd":
        from compression import zstd
        return zstd.decompress(style[9:])
    return style


def find_timeline_bin(folder, media_id):
    if any(clip.GetUniqueId() == media_id for clip in folder.GetClipList() or []):
        return folder
    for child in folder.GetSubFolderList() or []:
        result = find_timeline_bin(child, media_id)
        if result:
            return result
    return None


def check_timeline_dependencies(project, timeline, media_id):
    for index in range(1, project.GetTimelineCount() + 1):
        other = project.GetTimelineByIndex(index)
        if other.GetUniqueId() == timeline.GetUniqueId():
            continue
        for kind in ("video", "audio"):
            for track in range(1, other.GetTrackCount(kind) + 1):
                for item in other.GetItemListInTrack(kind, track) or []:
                    media = item.GetMediaPoolItem()
                    if media and media.GetUniqueId() == media_id:
                        raise ValueError(f"「{other.GetName()}」正在引用这条时间线。覆盖前需先处理该引用。")


def timeline_signature(timeline):
    settings = timeline.GetSettings()
    format_keys = ("timelineFrameRate", "timelineResolutionWidth", "timelineResolutionHeight", "timelineDropFrameTimecode")
    tracks = {}
    for kind in ("video", "audio", "subtitle"):
        for index in range(1, timeline.GetTrackCount(kind) + 1):
            items = []
            for item in timeline.GetItemListInTrack(kind, index) or []:
                media = item.GetMediaPoolItem()
                path = media.GetClipProperty("File Path") if media else None
                items.append((item.GetName(), item.GetStart(), item.GetEnd(), item.GetSourceStartFrame(),
                              item.GetClipEnabled(), path))
            tracks[kind, index] = (timeline.GetTrackName(kind, index), timeline.GetIsTrackLocked(kind, index),
                                   timeline.GetIsTrackEnabled(kind, index), sorted(items, key=repr))
    return timeline.GetStartTimecode(), timeline.GetEndFrame(), tuple(settings.get(key) for key in format_keys), tracks


def apply_style(resolve_app, project, timeline, index, preset):
    if not 1 <= index <= timeline.GetTrackCount("subtitle"):
        raise ValueError("请选择要套用样式的字幕轨。")
    if project.IsRenderingInProgress():
        raise ValueError("当前项目正在渲染，请在渲染结束后套用。")
    media = timeline.GetMediaPoolItem()
    if not media:
        raise ValueError("媒体池里找不到要覆盖的时间线。")
    check_timeline_dependencies(project, timeline, media.GetUniqueId())
    pool = project.GetMediaPool()
    previous = project.GetCurrentTimeline()
    previous_bin = pool.GetCurrentFolder()
    destination_bin = find_timeline_bin(pool.GetRootFolder(), media.GetUniqueId())
    if not destination_bin:
        raise ValueError("找不到目标时间线所在的媒体池文件夹。")
    name = timeline.GetName()
    staging_name = f"字幕样式校验-{uuid4().hex[:10]}"
    old_name = f"字幕样式待覆盖-{uuid4().hex[:10]}"
    candidate = None
    renamed = committed = False
    try:
        with TemporaryDirectory(prefix="resolve-apply-subtitle-style-") as directory:
            folder = Path(directory)
            if not project.SetCurrentTimeline(timeline):
                raise ValueError("无法打开目标时间线。")
            expected = timeline_signature(timeline)
            playhead = timeline.GetCurrentTimecode()
            exported = folder / "source.drt"
            export_timeline(resolve_app, timeline, exported)
            styled = folder / (staging_name + ".drt")
            write_styled_archive(exported, styled, index, preset.style)
            if not pool.SetCurrentFolder(destination_bin):
                raise ValueError("无法打开目标时间线所在的媒体池文件夹。")
            candidate = pool.ImportTimelineFromFile(str(styled))
            if not candidate or not project.SetCurrentTimeline(candidate):
                raise ValueError("Resolve 无法打开套用样式的时间线。")
            if timeline_signature(candidate) != expected:
                raise ValueError("套用样式后的轨道或片段校验未通过。")
            if style_signature(capture_style(resolve_app, candidate, index)) != style_signature(preset.style):
                raise ValueError("套用后的字幕样式与所选预设不一致。")
            current_bin = find_timeline_bin(pool.GetRootFolder(), candidate.GetMediaPoolItem().GetUniqueId())
            if not current_bin or current_bin.GetUniqueId() != destination_bin.GetUniqueId():
                if not pool.MoveClips([candidate.GetMediaPoolItem()], destination_bin):
                    raise ValueError("无法将更新后的时间线放回原媒体池文件夹。")
            candidate.SetCurrentTimecode(playhead)
            if not timeline.SetName(old_name):
                raise ValueError("无法准备覆盖目标时间线。")
            renamed = True
            if not candidate.SetName(name):
                raise ValueError("无法恢复原时间线名称。")
            if not pool.DeleteTimelines([timeline]):
                raise ValueError("Resolve 无法完成时间线覆盖。")
            committed = True
        project.SetCurrentTimeline(candidate)
        return candidate
    finally:
        if not committed:
            if candidate:
                if renamed and candidate.GetName() == name:
                    candidate.SetName(staging_name)
                pool.DeleteTimelines([candidate])
            if renamed:
                timeline.SetName(name)
            if previous:
                project.SetCurrentTimeline(previous)
        if previous_bin:
            pool.SetCurrentFolder(previous_bin)


PANEL_STYLE = """
QWidget { background-color: #1d2027; color: #ecf0f7; font-size: 13px; }
QLabel { background: transparent; border: none; }
QComboBox, QLineEdit, QPushButton {
    background: #292e3a;
    border: 1px solid #424c60;
    border-radius: 7px;
    padding: 6px 11px;
    min-height: 19px;
}
QComboBox:hover, QLineEdit:focus, QPushButton:hover { border-color: #8297bf; }
QPushButton:pressed { background: #222a39; }
QComboBox:disabled, QLineEdit:disabled, QPushButton:disabled {
    color: #8390a5;
    background: #252932;
    border-color: #373f50;
}
QComboBox QAbstractItemView {
    background: #292e3a;
    color: #ecf0f7;
    selection-background-color: #354d76;
}
"""
HEADING_STYLE = "font-size: 21px; font-weight: bold; color: #f2f5fc;"
CAPTION_STYLE = "color: #aebbd1;"
SECTION_STYLE = "color: #cad8ef; font-weight: bold;"
PRIMARY_STYLE = """
QPushButton { background: #315caf; border-color: #5785de; color: #ffffff; font-weight: bold; }
QPushButton:hover { background: #3869c5; }
QPushButton:pressed { background: #254a91; }
QPushButton:disabled { background: #292f3d; border-color: #3c475c; color: #8390a5; }
"""
STATUS_COLORS = {
    "ready": ("#252b36", "#404d63", "#c4d1e7"),
    "success": ("#23342f", "#39594f", "#b6e2cd"),
    "error": ("#392b30", "#68434b", "#f2bec6"),
}


def set_panel_status(widget, message, kind="ready"):
    background, border, foreground = STATUS_COLORS[kind]
    widget.StyleSheet = (
        f"QLabel {{ background: {background}; border: 1px solid {border}; "
        f"border-radius: 7px; padding: 9px 12px; color: {foreground}; }}"
    )
    widget.Text = message


def show_panel(resolve_app, fusion_app, host):
    ui = fusion_app.UIManager
    old_window = ui.FindWindow(WINDOW_ID)
    if old_window:
        old_window.Show()
        old_window.Raise()
        return
    dispatcher = host.UIDispatcher(ui)
    manager = resolve_app.GetProjectManager()
    project = manager.GetCurrentProject()
    current = project.GetCurrentTimeline() if project else None
    timelines = [timeline for i in range(1, project.GetTimelineCount() + 1)
                 if (timeline := project.GetTimelineByIndex(i)).GetTrackCount("subtitle")] if project else []
    path = library_path()
    load_error = ""
    try:
        presets = load_presets(path)
    except (OSError, ValueError) as error:
        presets, load_error = [], str(error)

    window = dispatcher.AddWindow(
        {"ID": WINDOW_ID, "WindowTitle": "SRT 字幕样式预设",
         "Geometry": [200, 180, 600, 460], "MinimumSize": [525, 430],
         "StyleSheet": PANEL_STYLE},
        ui.VGroup({"Spacing": 10}, [
            ui.Label({"Text": "SRT 字幕样式预设", "StyleSheet": HEADING_STYLE, "Weight": 0}),
            ui.Label({"Text": "保存字幕轨的样式，下次可套用到另一条字幕轨。",
                      "StyleSheet": CAPTION_STYLE, "WordWrap": True, "Weight": 0}),
            ui.Label({"Text": "字幕轨", "StyleSheet": SECTION_STYLE, "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "时间线", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "timeline", "Enabled": bool(timelines)}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "轨道", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "track", "Enabled": bool(timelines)}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"Text": "样式预设", "StyleSheet": SECTION_STYLE}),
                ui.Label({"ID": "count", "StyleSheet": CAPTION_STYLE, "Weight": 0}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "预设", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "preset"}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"Text": "名称", "MinimumSize": [68, 0], "Weight": 0}),
                ui.LineEdit({"ID": "name", "PlaceholderText": "输入样式名称"}),
                ui.Button({"ID": "save", "Text": "保存轨道样式", "Weight": 0}),
                ui.Button({"ID": "rename", "Text": "重命名", "Enabled": False, "Weight": 0}),
            ]),
            ui.Label({"ID": "status", "WordWrap": True, "TextFormat": "PlainText", "Weight": 0}),
            ui.VGap(0, 1),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Button({"ID": "close", "Text": "关闭", "Weight": 0}),
                ui.HGap(0, 1),
                ui.Button({"ID": "apply", "Text": "套用并覆盖时间线", "Enabled": False,
                           "StyleSheet": PRIMARY_STYLE, "Weight": 0}),
            ]),
        ]),
    )
    widgets = window.GetItems()
    status = widgets["status"]

    def selected_preset():
        index = widgets["preset"].CurrentIndex - 1
        return (index, presets[index]) if 0 <= index < len(presets) else (len(presets), None)

    def update_buttons():
        _, preset = selected_preset()
        widgets["save"].Text = "替换所选预设" if preset else "保存轨道样式"
        widgets["save"].Enabled = bool(timelines) and not load_error
        widgets["rename"].Enabled = preset is not None and not load_error
        widgets["apply"].Enabled = bool(timelines) and preset is not None and not load_error

    def preset_changed(_):
        _, preset = selected_preset()
        widgets["name"].Text = preset.name if preset else ""
        update_buttons()

    def refresh_presets(selected=0):
        choices = widgets["preset"]
        choices.Clear()
        choices.AddItem("保存新样式")
        for preset in presets:
            choices.AddItem(preset.name)
        choices.CurrentIndex = selected
        widgets["count"].Text = f"已保存 {len(presets)} / {LIMIT}"
        preset_changed(None)

    def refresh_tracks(_):
        chooser = widgets["track"]
        chooser.Clear()
        if timelines and 0 <= widgets["timeline"].CurrentIndex < len(timelines):
            timeline = timelines[widgets["timeline"].CurrentIndex]
            for index in range(1, timeline.GetTrackCount("subtitle") + 1):
                chooser.AddItem(f"ST{index} · {timeline.GetTrackName('subtitle', index)}")
        else:
            chooser.AddItem("没有字幕轨")

    def selected_target():
        active_project = manager.GetCurrentProject()
        if not timelines or not active_project or active_project.GetUniqueId() != project.GetUniqueId():
            raise ValueError("请打开含字幕轨的项目，再重新打开工具。")
        return widgets["timeline"].CurrentIndex, widgets["track"].CurrentIndex + 1

    def save_preset(_):
        nonlocal presets
        try:
            index, preset = selected_preset()
            name = preset.name if preset else widgets["name"].Text.strip()
            if not name:
                raise ValueError("请输入样式名称。")
            if preset is None and len(presets) == LIMIT:
                raise ValueError("已保存 10 个样式。可选择一个预设并替换它。")
            timeline_index, track = selected_target()
            style = capture_style(resolve_app, timelines[timeline_index], track)
            presets = store_preset(path, presets, index, Preset(name, style))
            refresh_presets(index + 1)
            set_panel_status(status, f"已保存样式「{name}」。", "success")
        except Exception as error:
            set_panel_status(status, f"保存失败：{error}", "error")

    def rename_preset(_):
        nonlocal presets
        try:
            index, preset = selected_preset()
            if not preset:
                raise ValueError("请先选择要重命名的样式。")
            name = widgets["name"].Text.strip()
            presets = store_preset(path, presets, index, Preset(name, preset.style))
            refresh_presets(index + 1)
            set_panel_status(status, f"已重命名为「{name}」。", "success")
        except Exception as error:
            set_panel_status(status, f"重命名失败：{error}", "error")

    def apply_preset(_):
        widgets["apply"].Enabled = False
        try:
            _, preset = selected_preset()
            if not preset:
                raise ValueError("请先选择要套用的样式。")
            timeline_index, track = selected_target()
            timeline = apply_style(resolve_app, project, timelines[timeline_index], track, preset)
            timelines[timeline_index] = timeline
            set_panel_status(status, f"已将「{preset.name}」套用到「{timeline.GetName()}」的 ST{track}。",
                             "success")
        except Exception as error:
            set_panel_status(status, f"套用失败：{error}", "error")
        finally:
            update_buttons()

    window.On[WINDOW_ID].Close = lambda _: dispatcher.ExitLoop()
    window.On["close"].Clicked = lambda _: dispatcher.ExitLoop()
    window.On["timeline"].CurrentIndexChanged = refresh_tracks
    window.On["preset"].CurrentIndexChanged = preset_changed
    window.On["save"].Clicked = save_preset
    window.On["rename"].Clicked = rename_preset
    window.On["apply"].Clicked = apply_preset
    for timeline in timelines:
        widgets["timeline"].AddItem(timeline.GetName())
    if timelines and current:
        widgets["timeline"].CurrentIndex = next((i for i, timeline in enumerate(timelines)
                                                if timeline.GetUniqueId() == current.GetUniqueId()), 0)
    if not timelines:
        widgets["timeline"].AddItem("没有含字幕轨的时间线")
    refresh_tracks(None)
    refresh_presets()
    if load_error:
        set_panel_status(status, f"无法读取预设：{load_error}", "error")
    elif not timelines:
        set_panel_status(status, "当前项目没有含字幕轨的时间线。请打开相应项目后重新运行。")
    else:
        set_panel_status(status, "选好字幕轨后可保存样式，或选择已有预设套用到该轨。")
    window.Show()
    try:
        dispatcher.RunLoop()
    finally:
        window.Hide()


if all(name in globals() for name in ("resolve", "fusion", "bmd")):
    show_panel(resolve, fusion, bmd)
