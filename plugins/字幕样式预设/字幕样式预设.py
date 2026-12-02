# DaFenQi Plugin Version: 1.0.1
"""Save and apply native DaVinci Resolve subtitle-track styles."""

from base64 import b64decode
from dataclasses import dataclass
from functools import lru_cache
from html import escape
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory
from typing import Optional
from uuid import uuid4
from xml.etree import ElementTree as ET
from zipfile import ZipFile
import json
import math
import os
import re
import struct
import sys


WINDOW_ID = "com.srt-subtitle-style-presets.panel"
LEGACY_LIMIT = 10
STYLE_KEY = "EffectFiltersBA".encode("utf-16-be")
STYLE_FIELD = struct.pack(">I", len(STYLE_KEY)) + STYLE_KEY


@dataclass(frozen=True)
class Preset:
    name: str
    style: Optional[bytes]
    source_kind: Optional[str] = None


def library_path():
    if sys.platform == "darwin":
        root = Path.home() / "Library" / "Application Support"
    elif sys.platform == "win32":
        root = Path(os.environ.get("APPDATA") or (Path.home() / "AppData" / "Roaming"))
    else:
        root = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config"))
    return root / "Blackmagic Design" / "DaVinci Resolve" / "SRT Subtitle Style Presets" / "styles.json"


def load_legacy_presets(path):
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
        records = payload["presets"]
        if payload["version"] != 1 or not isinstance(records, list) or len(records) > LEGACY_LIMIT:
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


@dataclass(frozen=True)
class SharedPreset:
    name: str
    styles: dict[str, Optional[bytes]]


TARGET_NAMES = {"subtitle": "SRT 字幕", "text": "普通文本"}


def load_shared_presets(path, legacy_subtitle_path):
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        migrated = {}
        for kind, legacy in (("subtitle", legacy_subtitle_path),
                             ("text", legacy_subtitle_path.with_name("native-text-styles.json"))):
            for item in load_legacy_presets(legacy):
                key = item.name.strip().casefold()
                if key not in migrated:
                    migrated[key] = SharedPreset(item.name.strip(), {})
                migrated[key].styles[kind] = item.style
        return list(migrated.values())
    except (UnicodeError, ValueError) as error:
        raise ValueError("无法读取共用预设。") from error

    try:
        if payload["version"] != 1 or not isinstance(payload["presets"], list):
            raise ValueError("Invalid shared preset list")
        seen = set()
        result = []
        for record in payload["presets"]:
            name = record["name"].strip()
            styles = record["styles"]
            if (not name or name.casefold() in seen or not isinstance(styles, dict)
                    or not styles or set(styles) - TARGET_NAMES.keys()):
                raise ValueError("Invalid shared preset")
            seen.add(name.casefold())
            if "text" in styles and not styles["text"]:
                raise ValueError("Missing native title style")
            result.append(SharedPreset(name, {kind: bytes.fromhex(value) if value is not None else None
                                              for kind, value in styles.items()}))
        return result
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise ValueError("无法读取共用预设。") from error


def store_shared_preset(path, legacy_subtitle_path, presets, index, preset):
    name = preset.name.strip()
    if not name:
        raise ValueError("请输入样式名称。")
    kind, = preset.styles
    if any(other != index and kind in item.styles and item.name.casefold() == name.casefold()
           for other, item in enumerate(presets)):
        raise ValueError("已有同名样式，请输入另一个名称。")
    updated = without_preset_style(presets, index, kind)
    for other, item in enumerate(updated):
        if item.name.casefold() == name.casefold():
            name = item.name
            updated[other] = SharedPreset(name, {**item.styles, **preset.styles})
            break
    else:
        updated.insert(index, SharedPreset(name, preset.styles))
    return write_shared_presets(path, legacy_subtitle_path, presets, updated), name


def without_preset_style(presets, index, kind):
    updated = list(presets)
    if index < len(updated):
        item = updated[index]
        styles = {name: style for name, style in item.styles.items() if name != kind}
        updated[index:index + 1] = [SharedPreset(item.name, styles)] if styles else []
    return updated


def write_shared_presets(path, legacy_subtitle_path, previous, updated):
    if load_shared_presets(path, legacy_subtitle_path) != previous:
        raise ValueError("预设已在另一处更新，请点「刷新项目」后重试。")
    payload = {"version": 1, "presets": [
        {"name": item.name, "styles": {kind: value.hex() if value is not None else None
                                      for kind, value in item.styles.items()}}
        for item in updated
    ]}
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
    start_timecode = timeline.GetStartTimecode()
    rate = str(settings.get("timelineFrameRate") or "").split()
    dimensions = tuple(str(settings.get(key) or "") for key in ("timelineResolutionWidth", "timelineResolutionHeight"))
    drop_frame = (str(settings.get("timelineDropFrameTimecode")).lower() in ("1", "true")
                  or ";" in start_timecode or "DF" in rate)
    timeline_format = (float(rate[0]) if rate else None, dimensions, drop_frame)
    tracks = {}
    for kind in ("video", "audio", "subtitle"):
        for index in range(1, timeline.GetTrackCount(kind) + 1):
            items = []
            for item in timeline.GetItemListInTrack(kind, index) or []:
                media = item.GetMediaPoolItem()
                path = media.GetClipProperty("File Path") if media else None
                if isinstance(path, str) and os.path.isabs(path) and os.path.exists(path):
                    path = os.path.realpath(path)
                items.append((item.GetName(), item.GetStart(), item.GetEnd(), item.GetSourceStartFrame(),
                              item.GetClipEnabled(), path))
            tracks[kind, index] = (timeline.GetTrackName(kind, index), timeline.GetIsTrackLocked(kind, index),
                                   timeline.GetIsTrackEnabled(kind, index), sorted(items, key=repr))
    return start_timecode.replace(";", ":"), timeline.GetEndFrame(), timeline_format, tracks


def verify_imported_timeline(timeline, expected):
    actual = timeline_signature(timeline)
    for field, before, after in zip(("起始时间码", "结束位置", "帧率或分辨率"), expected, actual):
        if before != after:
            raise ValueError(f"导入后{field}发生变化（{before} → {after}）。原时间线已保留。")
    old_tracks, new_tracks = expected[3], actual[3]
    if old_tracks.keys() != new_tracks.keys():
        raise ValueError("导入后视频、音频或字幕轨数量发生变化。原时间线已保留。")
    labels = {"video": "V", "audio": "A", "subtitle": "ST"}
    for (kind, index), (name, locked, enabled, items) in old_tracks.items():
        new_name, new_locked, new_enabled, new_items = new_tracks[kind, index]
        label = f"{labels[kind]}{index}"
        if len(items) != len(new_items):
            raise ValueError(f"导入后 {label} 片段数发生变化（{len(items)} → {len(new_items)}）。原时间线已保留。")
        for before, after in zip(items, new_items):
            for field, value, restored in zip(("名称", "起点", "终点", "源入点", "启用状态", "媒体链接"), before, after):
                if value != restored:
                    raise ValueError(f"导入后 {label} 第 {before[1]} 帧片段的{field}发生变化。原时间线已保留。")
        if new_name != name:
            timeline.SetTrackName(kind, index, name)
        if new_enabled != enabled:
            timeline.SetTrackEnable(kind, index, enabled)
        if new_locked != locked:
            timeline.SetTrackLock(kind, index, locked)
    if timeline_signature(timeline) != expected:
        raise ValueError("导入后无法恢复原轨道的名称、锁定或显示状态。原时间线已保留。")


def apply_style(resolve_app, project, timeline, index, preset, attributes=None):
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
            style, fields = preset.style, []
            source_kind = preset.source_kind or "subtitle"
            if source_kind != "subtitle" or attributes is not None:
                with ZipFile(exported) as archive:
                    target_style = track_style(archive_track(archive, index)[3])
                style, fields = merge_style_attributes(style, source_kind, target_style, "subtitle", attributes)
            write_styled_archive(exported, styled, index, style)
            if not pool.SetCurrentFolder(destination_bin):
                raise ValueError("无法打开目标时间线所在的媒体池文件夹。")
            candidate = pool.ImportTimelineFromFile(str(styled))
            if not candidate or not project.SetCurrentTimeline(candidate):
                raise ValueError("Resolve 无法打开套用样式的时间线。")
            verify_imported_timeline(candidate, expected)
            if style_signature(capture_style(resolve_app, candidate, index)) != style_signature(style):
                raise ValueError("Resolve 读回的字幕样式与预期不一致。")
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
        return candidate, fields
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


def encode_varint(value):
    result = bytearray()
    while value >= 128:
        result.append((value & 127) | 128)
        value >>= 7
    result.append(value)
    return bytes(result)


def read_varint(data, cursor):
    value = 0
    for shift in range(0, 70, 7):
        if cursor >= len(data):
            raise ValueError("标题参数数据已截断。")
        byte = data[cursor]
        cursor += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, cursor
    raise ValueError("无法读取 Resolve 的标题参数。")


def message_fields(data):
    cursor = 0
    while cursor < len(data):
        begin = cursor
        key, cursor = read_varint(data, cursor)
        if key < 8:
            raise ValueError("无法读取标题参数编号。")
        wire = key % 8
        if wire == 0:
            value, cursor = read_varint(data, cursor)
        elif wire in (1, 2, 5):
            length, cursor = read_varint(data, cursor) if wire == 2 else (8 if wire == 1 else 4, cursor)
            if cursor + length > len(data):
                raise ValueError("标题参数数据已截断。")
            value = data[cursor:cursor + length]
            cursor += length
        else:
            raise ValueError("不支持此版本的 Resolve 标题参数。")
        yield key // 8, value, data[begin:cursor]


def encode_message(field, value):
    return encode_varint(field * 8 + 2) + encode_varint(len(value)) + value


STYLE_ATTRIBUTES = {"font": "字体", "color": "字色", "position": "位置", "stroke": "描边", "shadow": "阴影"}
STYLE_SECTIONS = {56: ("stroke", 4), 16: ("shadow", 2)}
NATIVE_EFFECTS = {48, 4} | STYLE_SECTIONS.keys()
PRIMARY_EFFECT = {"subtitle": 136, "text": 48}


@dataclass(frozen=True)
class TitleTarget:
    track: int
    start: int
    end: int


def native_title_target(resolve_app, timeline):
    if not timeline or resolve_app.GetCurrentPage() != "edit":
        raise ValueError("请在剪辑页选中一条普通「文本」标题。")
    clips = timeline.GetSelectedClips() or []
    if len(clips) != 1:
        raise ValueError("请恰好选中一条普通「文本」标题。")
    clip = clips[0]
    position = clip.GetPosition() or {}
    if (position.get("trackType") != "video" or clip.GetMediaPoolItem()
            or clip.GetFusionCompCount() != 0):
        raise ValueError("当前选择不是普通「文本」标题。")
    track = int(position.get("trackIndex") or 0)
    start, end = clip.GetStart(), clip.GetEnd()
    if (not 1 <= track <= timeline.GetTrackCount("video") or int(start) != start
            or int(end) != end or end <= start):
        raise ValueError("无法确认标题的轨道和帧范围。")
    return TitleTarget(track, int(start), int(end))


def native_title_xml(archive, target):
    paths = [name for name in archive.namelist() if name.startswith("SeqContainer/") and name.endswith(".xml")]
    if len(paths) != 1:
        raise ValueError("这条时间线的归档结构暂不支持。")
    path, = paths
    data = archive.read(path)
    xml_data = re.sub(rb"(</?)([A-Za-z_][\w.-]*(?:::[A-Za-z_][\w.-]*)+)(?=[\s/>])",
                      lambda match: match[1] + match[2].replace(b"::", b"__"), data)
    tracks = ET.fromstring(xml_data).findall("VideoTrackVec/Element/Sm2TiTrack")
    if not 1 <= target.track <= len(tracks):
        raise ValueError("归档中找不到选中的视频轨。")
    matches = []
    for item in tracks[target.track - 1].findall("Items/Element/Sm2TiGenerator"):
        if (item.findtext("PrettyType") == "Rich" and int(item.findtext("Start")) == target.start
                and int(item.findtext("Duration")) == target.end - target.start):
            matches.append(item)
    if len(matches) != 1:
        raise ValueError("无法确认选中片段为普通「文本」标题。")
    element = matches[0]
    return path, data, element.attrib["DbId"], element.findtext("EffectFiltersBA") or ""


def checked_value(data, number):
    values = [value for field, value, _ in message_fields(data) if field == number]
    if len(values) != 1:
        raise ValueError("该标题的样式参数格式暂不支持。")
    return values[0]


def replace_message(data, field_number, replacement):
    checked_value(data, field_number)
    return b"".join(encode_message(field, replacement) if field == field_number else raw
                    for field, _, raw in message_fields(data))


def effect_records(blob):
    if not blob or len(blob) < 9 or blob[:4] != b"\0\0\0\x02" or int.from_bytes(blob[4:8], "big") != len(blob) - 8:
        raise ValueError("无法读取普通文本标题的样式数据。")
    data = blob[9:]
    if blob[8] == 0x81 and data.startswith(b"\x28\xb5\x2f\xfd"):
        from compression import zstd
        data = zstd.decompress(data)
    elif blob[8] != 0x80:
        raise ValueError("该标题样式的压缩格式暂不支持。")
    records = list(message_fields(data))
    effects = {}
    for field, value, _ in records:
        if field == 1:
            key = checked_value(value, 1)
            if key in effects:
                raise ValueError("标题含有重复的效果，无法安全替换。")
            effects[key] = value
    return records, effects


def title_effect_records(blob):
    records, effects = effect_records(blob)
    if 48 not in effects:
        raise ValueError("选中的是不受支持的标题类型。")
    return records, effects


def rich_document(effect):
    matches = [value for field, value, _ in message_fields(effect)
               if field == 9 and value and checked_value(value, 1) == 15]
    if len(matches) != 1:
        raise ValueError("找不到唯一的普通文本内容。")
    rich = matches[0]
    wrapper = checked_value(rich, 3)
    value = checked_value(wrapper, 1)
    return rich, wrapper, value, checked_value(value, 8)


def text_span(document):
    # The existing subtitle converter uses this Resolve rich document layout.
    # Refuse documents with several formatting runs or an unknown layout.
    if len(document) < 51 or document[30:33] != b"\x38\x04\x00":
        raise ValueError("此标题的富文本结构暂不支持。")
    block_size, text_size = struct.unpack_from("<II", document, 33)
    end = 41 + text_size
    suffix = document[end:]
    if (text_size < 4 or text_size % 2 or block_size != text_size + 10
            or document[end - 4:end] != b"\x02\0\0\0" or len(suffix) < 6
            or suffix[:2] not in (b"\x01\0", b"\x04\x01")
            or struct.unpack_from("<I", suffix, 2)[0] != len(suffix) - 2):
        raise ValueError("此标题含有不受支持的格式分段。")
    text = document[41:end - 4]
    text.decode("utf-16-le")
    return end, text


def with_title_text(effect, text):
    document = rich_document(effect)[-1]
    end, _ = text_span(document)
    updated = (document[:33] + struct.pack("<II", len(text) + 14, len(text) + 4)
               + text + document[end - 4:])
    return with_title_document(effect, updated)


def with_title_document(effect, document):
    rich, wrapper, value, _ = rich_document(effect)
    document = struct.pack("<I", len(document)) + document[4:]
    updated_value = replace_message(value, 8, document)
    updated_wrapper = replace_message(wrapper, 1, updated_value)
    updated_rich = replace_message(rich, 3, updated_wrapper)
    return b"".join(encode_message(field, updated_rich) if field == 9 and value == rich else raw
                    for field, value, raw in message_fields(effect))


def default_title_effect():
    # Resolve represents an untouched Basic Title by omitting its effect blob.
    text = "Basic Title".encode("utf-16-le")
    font = "Open Sans".encode("utf-16-le")
    fill = "#ffffff".encode("utf-16-le")
    run = (struct.pack("<I", len(font) + 4) + font + struct.pack("<f", 96)
           + b"\x04" + struct.pack("<I", len(fill) + 4) + fill
           + struct.pack("<f", 1.0) + b"\xec\xff\x0e\x03")
    document = (bytes.fromhex("0bb100000a0000006200610060000f0000000800000001000000380400")
                + struct.pack("<II", len(text) + 14, len(text) + 4) + text + b"\x02\0\0\0"
                + b"\x04\x01" + struct.pack("<I", len(run) + 4) + run)
    document = struct.pack("<I", len(document) + 4) + document
    wrapper = encode_message(1, encode_message(8, document))
    rich = b"\x08\x0f" + encode_message(3, wrapper) + encode_message(4, wrapper)
    return b"\x08\x30\x18\0" + encode_message(9, rich)


def initialized_title_blob(blob):
    records, effects = effect_records(blob) if blob else ([], {})
    effect = effects.get(48, b"")
    if effect_parameter(effect, 15) is not None:
        return blob
    basic = default_title_effect()
    if effect:
        effect += encode_message(9, effect_parameter(basic, 15))
    else:
        effect = basic
    return title_effect_blob(replace_effect_records(records, {48: effect}))


def title_effect_blob(records):
    from compression import zstd

    payload = b"\x81" + zstd.compress(b"".join(records))
    return struct.pack(">II", 2, len(payload)) + payload


def effect_parameter(effect, number):
    matches = [value for field, value, _ in message_fields(effect)
               if field == 9 and value and checked_value(value, 1) == number]
    if len(matches) > 1:
        raise ValueError("样式参数重复，无法转换。")
    return matches[0] if matches else None


def parameter_slot(parameter):
    wrapper = checked_value(parameter, 3)
    return wrapper, checked_value(wrapper, 1)


def with_parameter_value(effect, parameter, slot, replacement):
    wrapper, value = parameter_slot(parameter)
    modified = replace_message(parameter, 3, replace_message(wrapper, 1, replace_message(value, slot, replacement)))
    return b"".join(encode_message(9, modified) if field == 9 and value == parameter else raw
                    for field, value, raw in message_fields(effect))


def checked_style_font(family):
    if not family or not family.strip() or "," in family or len(family) > 256 or not family.isprintable():
        raise ValueError("无法识别字体名称。")
    return family


def title_font_span(document):
    end, _ = text_span(document)
    start = end + 6
    if start + 4 > len(document):
        raise ValueError("普通文本的字体字段已截断。")
    size = struct.unpack_from("<I", document, start)[0]
    if size < 6 or size % 2 or start + size + 4 > len(document):
        raise ValueError("无法读取普通文本的字体字段。")
    return end, start + size, checked_style_font(document[start + 4:start + size].decode("utf-16-le"))


def subtitle_font_descriptor(effect):
    parameter = effect_parameter(effect, 18)
    if parameter is None:
        raise ValueError("字幕轨未保存显式的字体设置。")
    descriptor = checked_value(parameter_slot(parameter)[1], 3).decode("utf-8").split(",")
    if len(descriptor) < 10:
        raise ValueError("无法读取字幕轨字体设置。")
    checked_style_font(descriptor[0])
    return parameter, descriptor


def read_style_font(effect, kind):
    if kind == "subtitle":
        return subtitle_font_descriptor(effect)[1][0]
    return title_font_span(rich_document(effect)[-1])[2]


def with_style_font(effect, kind, family):
    if kind == "subtitle":
        parameter, descriptor = subtitle_font_descriptor(effect)
        descriptor[0] = family
        return with_parameter_value(effect, parameter, 3, ",".join(descriptor).encode("utf-8"))
    document = rich_document(effect)[-1]
    end, font_end, _ = title_font_span(document)
    encoded = family.encode("utf-16-le")
    tail = struct.pack("<I", 4 + len(encoded)) + encoded + document[font_end:]
    return with_title_document(effect, document[:end + 2] + struct.pack("<I", 4 + len(tail)) + tail)


def title_color_span(document):
    # The font style name may be present between the size and fill color.
    _, font_end, _ = title_font_span(document)
    colors = list(re.finditer(rb"\x12\0\0\0#\0(?:[0-9a-fA-F]\0){6}|"
                              rb"\x16\0\0\0#\0(?:[0-9a-fA-F]\0){8}", document[font_end + 4:]))
    if len(colors) != 1:
        raise ValueError("普通文本的字色格式暂不支持。")
    return font_end + 4 + colors[0].start(), font_end + 4 + colors[0].end()


def subtitle_color(effect):
    parameter = effect_parameter(effect, 6)
    if parameter is None:
        return (255, 255, 255, 255)
    color = checked_value(parameter_slot(parameter)[1], 6)
    if len(color) != 11 or color[0] != 1:
        raise ValueError("无法读取 SRT 字幕的字色。")
    alpha, red, green, blue, _ = struct.unpack_from(">5H", color, 1)
    return tuple(round(channel / 257) for channel in (red, green, blue, alpha))


def read_style_color(effects, kind):
    if kind == "subtitle":
        return subtitle_color(effects.get(136, b""))[:3]
    document = rich_document(effects[PRIMARY_EFFECT[kind]])[-1]
    start, end = title_color_span(document)
    return tuple(bytes.fromhex(document[start + 4:end].decode("utf-16-le")[-6:]))


def with_title_color(effect, source_effect):
    source = rich_document(source_effect)[-1]
    color_start, color_end = title_color_span(source)
    color = source[color_start:color_end]

    target = rich_document(effect)[-1]
    run_start, _ = text_span(target)
    start, end = title_color_span(target)
    updated = target[:start] + color + target[end:]
    run_size = len(updated) - run_start - 2
    updated = updated[:run_start + 2] + struct.pack("<I", run_size) + updated[run_start + 6:]
    return with_title_document(effect, updated)


def with_subtitle_color(effect, source_effect):
    red, green, blue, alpha = subtitle_color(source_effect)
    fill = f"#{red:02x}{green:02x}{blue:02x}".encode("utf-16-le")
    document = rich_document(effect)[-1]
    run, _ = text_span(document)
    start, end = title_color_span(document)
    tail = document[end:]
    if len(tail) == 8:
        tail = struct.pack("<f", alpha / 255) + tail[4:]
    elif alpha != 255:
        raise ValueError("无法在此普通文本中写入 SRT 字幕的字色透明度。")
    updated = document[:start] + struct.pack("<I", len(fill) + 4) + fill + tail
    updated = updated[:run + 2] + struct.pack("<I", len(updated) - run - 2) + updated[run + 6:]
    return with_title_document(effect, updated)


def style_position(parameter):
    vector = checked_value(parameter_slot(parameter)[1], 7)
    if len(vector) != 16 or not all(math.isfinite(axis) for axis in struct.unpack(">dd", vector)):
        raise ValueError("无法读取样式的位置参数。")
    return vector


def replace_effect_records(records, replacements):
    pending = dict(replacements)
    for field, value, raw in records:
        effect_id = checked_value(value, 1) if field == 1 else None
        if effect_id not in pending:
            yield raw
            continue
        replacement = pending.pop(effect_id)
        if replacement is not None:
            yield encode_message(1, replacement)
    for replacement in pending.values():
        if replacement is not None:
            yield encode_message(1, replacement)


def section_selector(effect):
    selectors = [value for field, value, _ in message_fields(effect) if field == 7]
    if len(selectors) > 1 or (selectors and not isinstance(selectors[0], int)):
        raise ValueError("无法确认样式效果的格式。")
    return selectors[0] if selectors else None


def convert_section(section, target_section, target_kind, label, text_selector):
    # Resolve uses the same shadow and stroke effect types for both objects.
    # SRT 转普通文本 uses these section selectors when building a native Text title.
    if section is None:
        return None
    fields = list(message_fields(section))
    selector = section_selector(section)
    if fields[0][0] != 1:
        raise ValueError(f"无法确认{label}的效果格式。")
    if target_kind == "text":
        target_selector = text_selector
    else:
        if selector != text_selector:
            raise ValueError(f"无法识别普通文本的{label}设置。")
        if target_section is None:
            raise ValueError(f"请在目标字幕轨的检查器中先设置一次{label}，再套用预设。")
        target_selector = section_selector(target_section)
    header = fields[0][2]
    if target_selector is not None:
        header += encode_varint(7 << 3) + encode_varint(target_selector)
    return header + b"".join(raw for field, _, raw in fields[1:] if field != 7)


def merge_style_attributes(source_blob, source_kind, target_blob, target_kind, attributes=None):
    can_apply_color = target_kind == "text"
    selected = STYLE_ATTRIBUTES.keys() if attributes is None else attributes
    if not selected or selected - STYLE_ATTRIBUTES.keys():
        raise ValueError("请至少选择一项可套用的属性。")
    if "color" in selected and not can_apply_color:
        if attributes is not None:
            raise ValueError("单独套用字色目前支持普通文本之间。")
        selected = selected - {"color"}
    if not target_blob:
        raise ValueError("目标还没有可读的样式。请在检查器调整一次样式后再套用。")
    if not source_blob and source_kind != "subtitle":
        raise ValueError("该预设没有可读的样式。请在检查器调整样式后重新保存。")
    replacements, fields = {}, []
    try:
        _, source_effects = effect_records(source_blob) if source_blob else ([], {})
        records, target_effects = effect_records(target_blob)
        if selected & {"font", "position", "color"}:
            effect_id = PRIMARY_EFFECT[target_kind]
            source = source_effects.get(PRIMARY_EFFECT[source_kind], b"")
            updated = target_effects.get(effect_id, b"")
            if "font" in selected:
                if source_kind != "subtitle" or effect_parameter(source, 18) is not None:
                    updated = with_style_font(updated, target_kind, read_style_font(source, source_kind))
                    fields.append(STYLE_ATTRIBUTES["font"])
                elif attributes is not None:
                    raise ValueError("这条 SRT 字幕预设没有保存字体设置。")
            if "color" in selected:
                updated = (with_subtitle_color(updated, source) if source_kind == "subtitle"
                           else with_title_color(updated, source))
                fields.append(STYLE_ATTRIBUTES["color"])
            if "position" in selected:
                source_position = effect_parameter(source, 17)
                target_position = effect_parameter(updated, 17)
                if source_position and (target_position or target_kind == "text"):
                    vector = style_position(source_position)
                    if target_position:
                        style_position(target_position)
                        updated = with_parameter_value(updated, target_position, 7, vector)
                    else:
                        updated += encode_message(9, source_position)
                    fields.append(STYLE_ATTRIBUTES["position"])
                elif attributes is not None:
                    raise ValueError("请先在检查器设置位置，确保预设和目标都保存了位置。")
            replacements[effect_id] = updated

        for section_id, (attribute, text_selector) in STYLE_SECTIONS.items():
            if attribute not in selected:
                continue
            source_section = source_effects.get(section_id)
            target_section = target_effects.get(section_id)
            if source_section is None and target_section is None:
                continue
            label = STYLE_ATTRIBUTES[attribute]
            replacements[section_id] = (
                source_section if source_kind == target_kind else
                convert_section(source_section, target_section, target_kind, label, text_selector)
            )
            fields.append(label)
    except (KeyError, TypeError, ValueError, struct.error) as error:
        raise ValueError(f"无法套用所选属性。{error}") from error
    if not fields:
        raise ValueError("预设和目标都没有所选效果，当前样式无需更新。")
    return title_effect_blob(replace_effect_records(records, replacements)), fields

def capture_title_style(blob):
    _, effects = title_effect_records(blob)
    effects[48] = with_title_text(effects[48], b" \0")
    return title_effect_blob(encode_message(1, value) for key, value in effects.items() if key in NATIVE_EFFECTS)


def apply_title_blob(target_blob, style_blob):
    records, target = title_effect_records(target_blob)
    _, style = title_effect_records(style_blob)
    if set(style) - NATIVE_EFFECTS:
        raise ValueError("预设不是普通文本样式。")
    _, text = text_span(rich_document(target[48])[-1])
    replacement = dict(style)
    replacement[48] = with_title_text(style[48], text)
    for effect_id in NATIVE_EFFECTS - style.keys():
        replacement[effect_id] = None
    return title_effect_blob(replace_effect_records(records, replacement))


def read_title_blob(resolve_app, timeline, target, path):
    export_timeline(resolve_app, timeline, path)
    with ZipFile(path) as archive:
        return bytes.fromhex(native_title_xml(archive, target)[3])


def write_title_archive(source, destination, target, blob):
    with ZipFile(source) as original:
        path, data, clip_id, original_hex = native_title_xml(original, target)
        tag = rb'<Sm2TiGenerator\s+DbId="' + re.escape(clip_id.encode("ascii")) + rb'"\s*>'
        field = rb"<EffectFiltersBA>\s*" + re.escape(original_hex.strip().encode("ascii")) + rb"\s*</EffectFiltersBA>"
        if not original_hex:
            field = rb"(?:<EffectFiltersBA\s*/>|" + field + rb")"
        pattern = rb"(" + tag + rb"(?:(?!</Sm2TiGenerator>).)*?)" + field
        changed, count = re.subn(pattern, lambda match: match[1] + b"<EffectFiltersBA>"
                                 + blob.hex().encode("ascii") + b"</EffectFiltersBA>",
                                 data, flags=re.DOTALL)
        if count != 1:
            raise ValueError("无法安全地定位选中标题的样式字段。")
        with ZipFile(destination, "w") as result:
            for entry in original.infolist():
                result.writestr(entry, changed if entry.filename == path else original.read(entry))


def read_selected_title_style(resolve_app, timeline, target):
    with TemporaryDirectory(prefix="resolve-capture-text-style-") as directory:
        blob = read_title_blob(resolve_app, timeline, target, Path(directory) / "title.drt")
        return capture_title_style(initialized_title_blob(blob))


def title_styles_match(intended, actual):
    _, expected = title_effect_records(intended)
    _, restored = title_effect_records(actual)
    expected_title = expected.pop(48)
    actual_title = restored.pop(48)
    if expected != restored:
        return False
    def title_values(effect):
        fields = []
        parameters = []
        for field, value, raw in message_fields(effect):
            if field == 9 and value:
                parameters.append((checked_value(value, 1), value))
            elif field not in (7, 9):
                fields.append(raw)
        return fields, sorted(parameters)
    if title_values(expected_title) != title_values(actual_title):
        return False
    # Resolve recomputes the primary effect's shadow and stroke flags on import.
    section_mask = 0
    expected_sections = 0
    for section, (_, flag) in STYLE_SECTIONS.items():
        section_mask |= flag
        if section in expected and section_selector(expected[section]) == flag:
            expected_sections |= flag
    expected_flags = (section_selector(expected_title) or 0) & ~section_mask
    return (section_selector(actual_title) or 0) == (expected_flags | expected_sections)


def apply_selected_title_style(resolve_app, project, timeline, target, preset, attributes=None):
    if not preset.style and preset.source_kind != "subtitle":
        raise ValueError("这条预设没有可套用的普通文本样式。")
    if project.IsRenderingInProgress():
        raise ValueError("请等待当前渲染结束。")
    pool = project.GetMediaPool()
    candidate = None
    previous = project.GetCurrentTimeline()
    if not previous or previous.GetUniqueId() != timeline.GetUniqueId():
        raise ValueError("请回到选中文本所在的时间线后重试。")
    playhead = timeline.GetCurrentTimecode()
    signature = timeline_signature(timeline)
    try:
        with TemporaryDirectory(prefix="resolve-apply-text-style-") as directory:
            folder = Path(directory)
            source = folder / "source.drt"
            export_timeline(resolve_app, timeline, source)
            output = folder / (f"文本样式校验-{uuid4().hex[:10]}.drt")
            source_kind = preset.source_kind or "text"
            with ZipFile(source) as archive:
                target_style = initialized_title_blob(bytes.fromhex(native_title_xml(archive, target)[3]))
            if source_kind == "text" and attributes is None:
                intended, fields = apply_title_blob(target_style, preset.style), []
            else:
                intended, fields = merge_style_attributes(preset.style, source_kind, target_style, "text", attributes)
            write_title_archive(source, output, target, intended)
            candidate = pool.ImportTimelineFromFile(str(output))
            if not candidate or candidate.GetUniqueId() == timeline.GetUniqueId():
                candidate = None
                raise ValueError("Resolve 没有生成独立的结果时间线。")
            if not project.SetCurrentTimeline(candidate):
                raise ValueError("Resolve 无法打开套用样式的时间线。")
            verify_imported_timeline(candidate, signature)
            actual = read_title_blob(resolve_app, candidate, target, folder / "verified.drt")
            if not title_styles_match(intended, actual):
                raise ValueError("Resolve 未能原样读回标题样式，未应用更改。")
            names = {project.GetTimelineByIndex(i).GetName() for i in range(1, project.GetTimelineCount() + 1)}
            stem = f"{timeline.GetName()} - 文本样式"
            name = stem
            suffix = 2
            while name in names:
                name = f"{stem} {suffix}"
                suffix += 1
            if not candidate.SetName(name):
                raise ValueError("无法命名结果时间线。")
            candidate.SetCurrentTimecode(playhead)
            return candidate, fields
    except Exception:
        project.SetCurrentTimeline(previous)
        if candidate:
            pool.DeleteTimelines([candidate])
        raise


PANEL_STYLE = """
QWidget { color: #edf3ff; font-size: 13px; }
[objectName="@WINDOW_ID@"], QDialog, QMainWindow { background: #191f2e; }
QLabel { background: transparent; border: none; }
QCheckBox { color: #c5d4e9; spacing: 6px; }
QCheckBox:disabled { color: #8290a7; }
QComboBox, QLineEdit, QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #3b4a63, stop:1 #2c374d);
    border: 1px solid #506380;
    border-radius: 10px;
    padding: 5px 11px;
    min-height: 19px;
}
QComboBox:hover, QPushButton:hover { border-color: #88a4d2; }
QLineEdit:focus, QComboBox:focus, QPushButton:focus { border-color: #9cb7e0; }
QPushButton:pressed { background: #222c40; }
QPushButton:checked { background: #395b94; color: #ffffff; border-color: #789bd3; font-weight: bold; }
QPushButton:checked:hover, QPushButton:checked:focus { border-color: #a9c5f4; }
QComboBox:disabled, QLineEdit:disabled, QPushButton:disabled {
    color: #92a0b6;
    background: #293346;
    border-color: #42516a;
}
QComboBox { padding-right: 37px; }
QComboBox::drop-down {
    subcontrol-origin: border;
    subcontrol-position: top right;
    width: 28px;
    margin: 2px 2px 2px 0;
    border: none;
    background: rgba(23, 35, 56, 63);
    border-top-right-radius: 8px;
    border-bottom-right-radius: 8px;
}
QComboBox::drop-down:disabled { background: #293346; }
QComboBox::down-arrow { image: url("@COMBO_ARROW@"); width: 14px; height: 10px; }
QComboBox QAbstractItemView {
    background: #29364d;
    color: #edf3ff;
    outline: 0;
    border: 1px solid #4b5d79;
    selection-background-color: #395b94;
    selection-color: #ffffff;
}
QComboBox QAbstractItemView::item { min-height: 24px; padding: 3px 7px; }
QComboBox QAbstractItemView::item:hover { background: #344664; }
QComboBox QAbstractItemView::item:selected { background: #395b94; color: #ffffff; }
QTreeWidget {
    background: #242e42;
    alternate-background-color: #2d394f;
    border: 1px solid #4c617e;
    border-radius: 11px;
    padding: 4px;
    outline: 0;
}
QTreeWidget::item { min-height: 30px; padding: 3px 7px; border: none; }
QTreeWidget::item:hover { background: #344664; }
QTreeWidget::item:selected, QTreeWidget::item:selected:!active { background: #395b94; color: #ffffff; }
QScrollBar:vertical, QScrollBar:horizontal {
    background: #242e42;
    border: none;
    border-radius: 4px;
    margin: 0;
}
QScrollBar:vertical { width: 8px; }
QScrollBar:horizontal { height: 8px; }
QScrollBar::handle { background: #536c94; border-radius: 4px; }
QScrollBar::handle:hover { background: #6d8ab4; }
QScrollBar::handle:vertical { min-height: 24px; }
QScrollBar::handle:horizontal { min-width: 24px; }
QScrollBar::add-line, QScrollBar::sub-line { width: 0; height: 0; }
QScrollBar::add-page, QScrollBar::sub-page { background: transparent; }
QTreeWidget QHeaderView::section {
    padding: 6px 7px;
    color: #d3e0f5;
    background: #374861;
    border: none;
    border-bottom: 1px solid #536681;
}
"""
HEADING_STYLE = "font-size: 24px; font-weight: bold; color: #f1f6ff;"
CAPTION_STYLE = "color: #aab8ce;"
SECTION_STYLE = "color: #c4d6ef; font-weight: bold;"
PREVIEW_STYLE = """
QLabel {
    color: #f1f6ff;
    border: 1px solid #536781;
    border-radius: 11px;
    padding: 7px 10px;
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #394a65, stop:1 #2b384f);
}
"""
PRIMARY_STYLE = """
QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #5188e9, stop:1 #325fc1);
    border-color: #6a9af1; border-radius: 11px; color: #ffffff; font-weight: bold;
}
QPushButton:hover { background: #5687e0; }
QPushButton:pressed { background: #2b55a7; }
QPushButton:disabled { background: #303e57; border-color: #4b5c77; color: #8290a7; }
"""
STATUS_COLORS = {
    "ready": ("#27344a", "#4b607f", "#cad8ef"),
    "success": ("#243e39", "#467064", "#b9e6d5"),
    "error": ("#41303b", "#775264", "#f8c8d3"),
}


# Bundled chevron keeps the platform bevel out of the rounded combo box.
COMBO_ARROW = (
    "iVBORw0KGgoAAAANSUhEUgAAAA4AAAAKCAYAAACE2W/HAAACRUlEQVR4AQE6AsX9ANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3utLh93vS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fd70uH3utLh9wDS4fcAANLh9wDS4fcK"
    "0uH359Lh9//S4fd70uH3ANLh9wDS4fcA0uH3ANLh93vS4ff/0uH359Lh9wrS4fcAANLh9wDS4fcA"
    "0uH3MtLh9+fS4ff/0uH3e9Lh9wDS4fcA0uH3e9Lh9//S4ffn0uH3MtLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9zLS4ffn0uH3/9Lh93vS4fd70uH3/9Lh9+fS4fcy0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcy0uH359Lh9//S4ff/0uH359Lh9zLS4fcA0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcA0uH3MtLh9+fS4ffn0uH3MtLh9wDS4fcA0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcA0uH3ANLh9xnS4fcZ0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcAANLh9wDS4fcA"
    "0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA0uH3ANLh9wDS4fcA4Y6NKJfJyt4A"
    "AAAASUVORK5CYII="
)


def panel_style(asset_dir):
    arrow = Path(asset_dir) / "combo-arrow.png"
    arrow.write_bytes(b64decode(COMBO_ARROW))
    return PANEL_STYLE.replace("@COMBO_ARROW@", arrow.as_posix()).replace("@WINDOW_ID@", WINDOW_ID)


def set_panel_status(widget, message, kind="ready"):
    background, border, foreground = STATUS_COLORS[kind]
    widget.StyleSheet = (
        f"QTextEdit {{ background: {background}; border: 1px solid {border}; "
        f"border-radius: 10px; padding: 6px 8px; color: {foreground}; }}"
    )
    widget.PlainText = message


def window_geometry(path, default):
    try:
        with path.open(encoding="ascii") as saved:
            x, y = map(int, saved.read(64).split())
        if abs(x) <= 65536 and abs(y) <= 65536:
            return [x, y, *default[2:]]
    except (OSError, ValueError):
        pass
    return default


def save_window_position(path, geometry):
    x, y = int(geometry[1]), int(geometry[2])
    if abs(x) > 65536 or abs(y) > 65536:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = None
    try:
        with NamedTemporaryFile(mode="w", encoding="ascii", dir=path.parent, delete=False) as saved:
            temp = Path(saved.name)
            saved.write(f"{x} {y}\n")
        temp.replace(path)
    finally:
        if temp is not None:
            temp.unlink(missing_ok=True)


def show_panel(resolve_app, fusion_app, host):
    ui = fusion_app.UIManager
    old_window = ui.FindWindow(WINDOW_ID)
    if old_window and old_window.Visible:
        old_window.Raise()
        try:
            ui.QueueEvent(old_window.GetItems()["refresh_project"], "Clicked", {})
        except (AttributeError, KeyError, RuntimeError, TypeError):
            pass  # The Refresh button is also available in the open window.
        return
    dispatcher = host.UIDispatcher(ui)
    manager = resolve_app.GetProjectManager()
    project = None
    timelines = []
    subtitle_path = library_path()
    path = subtitle_path.with_name("shared-styles.json")
    presets, load_error = [], ""
    selected_name = None
    pending_delete = None
    rebuilding_list = False
    current_target = "subtitle"

    position_path = Path.home() / "Library" / "Application Support" / "DaFenQi" / "window-position-subtitle-style-presets.txt"
    assets = TemporaryDirectory(prefix="dafenqi-ui-")
    window = dispatcher.AddWindow(
        {"ID": WINDOW_ID, "WindowTitle": "字幕样式预设",
         "Geometry": window_geometry(position_path, [200, 180, 690, 650]), "MinimumSize": [560, 570],
         "StyleSheet": panel_style(assets.name)},
        ui.VGroup({"Spacing": 8}, [
            ui.Label({"Text": "字幕样式预设", "StyleSheet": HEADING_STYLE, "Weight": 0}),
            ui.Label({"Text": "分别保存和套用 SRT 字幕、普通文本的样式预设。",
                      "StyleSheet": CAPTION_STYLE, "WordWrap": True, "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"ID": "active_project", "TextFormat": "PlainText", "StyleSheet": CAPTION_STYLE}),
                ui.Button({"ID": "refresh_project", "Text": "刷新项目", "Weight": 0}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "套用目标", "MinimumSize": [68, 0], "Weight": 0,
                          "StyleSheet": SECTION_STYLE}),
                ui.Button({"ID": "target_subtitle", "Text": TARGET_NAMES["subtitle"], "Checkable": True,
                           "Checked": True, "Weight": 1}),
                ui.Button({"ID": "target_text", "Text": "普通文本", "Checkable": True,
                           "Checked": False, "Weight": 1}),
            ]),
            ui.Label({"ID": "target_hint", "WordWrap": True, "StyleSheet": CAPTION_STYLE,
                      "MinimumSize": [0, 20], "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "时间线", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "timeline", "Enabled": bool(timelines), "Weight": 1}),
                ui.Label({"Text": "轨道", "Weight": 0}),
                ui.ComboBox({"ID": "track", "Enabled": bool(timelines), "Weight": 1}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"ID": "count", "StyleSheet": SECTION_STYLE}),
                ui.Button({"ID": "new", "Text": "新建预设", "Weight": 0}),
                ui.Button({"ID": "delete", "Text": "删除预设", "Enabled": False, "Weight": 0}),
                ui.Button({"ID": "cancel_delete", "Text": "取消", "Visible": False, "Weight": 0}),
            ]),
            ui.Tree({"ID": "presets", "ColumnCount": 3, "RootIsDecorated": False,
                     "AlternatingRowColors": True, "UniformRowHeights": True,
                     "SelectionMode": "SingleSelection", "MinimumSize": [0, 170], "Weight": 1,
                     "Events": {"CurrentItemChanged": True, "ItemClicked": True}}),
            ui.Label({"ID": "preview", "TextFormat": "RichText", "StyleSheet": PREVIEW_STYLE,
                      "WordWrap": True, "MinimumSize": [0, 40], "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"Text": "名称", "MinimumSize": [68, 0], "Weight": 0}),
                ui.LineEdit({"ID": "name", "PlaceholderText": "输入样式名称"}),
                ui.Button({"ID": "save", "Text": "保存轨道样式", "Weight": 0}),
                ui.Button({"ID": "rename", "Text": "重命名", "Enabled": False, "Weight": 0}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 12}, [
                ui.Label({"Text": "套用属性", "MinimumSize": [68, 0], "Weight": 0,
                          "StyleSheet": SECTION_STYLE}),
                ui.CheckBox({"ID": "apply_all", "Text": "整套", "Checked": True, "Weight": 0}),
                *[ui.CheckBox({"ID": "apply_" + attribute, "Text": label, "Checked": False, "Weight": 0})
                  for attribute, label in STYLE_ATTRIBUTES.items()],
                ui.HGap(0, 1),
            ]),
            ui.TextEdit({"ID": "status", "ReadOnly": True,
                         "MinimumSize": [0, 58], "MaximumSize": [16777215, 96], "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Button({"ID": "close", "Text": "关闭", "Weight": 0}),
                ui.HGap(0, 1),
                ui.Button({"ID": "apply_to_text", "Text": "在副本套用到选中文本", "Enabled": False, "Weight": 0}),
                ui.Button({"ID": "apply", "Text": "套用并覆盖时间线", "Enabled": False,
                           "StyleSheet": PRIMARY_STYLE, "Weight": 0}),
            ]),
        ]),
    )
    widgets = window.GetItems()
    status = widgets["status"]

    def text_mode():
        return current_target == "text"

    chooser = widgets["presets"]
    header = chooser.NewItem()
    for column, title in enumerate(("预设名称", "样例", "来源")):
        header.Text[column] = title
    chooser.SetHeaderItem(header)
    for column, width in enumerate((183, 200, 132)):
        chooser.ColumnWidth[column] = width

    def selected_preset():
        return next(((index, preset) for index, preset in enumerate(presets)
                     if preset.name == selected_name and current_target in preset.styles),
                    (len(presets), None))

    @lru_cache(maxsize=256)
    def style_preview(kind, blob):
        try:
            effects = effect_records(blob)[1] if blob else {}
        except (ImportError, KeyError, TypeError, ValueError, struct.error):
            return "", None
        try:
            family = read_style_font(effects[PRIMARY_EFFECT[kind]], kind)
        except (KeyError, TypeError, ValueError, struct.error):
            family = ""
        try:
            rgb = read_style_color(effects, kind)
        except (KeyError, TypeError, ValueError, struct.error):
            rgb = None
        return family, rgb

    def update_row_sample(item, preset):
        family, rgb = style_preview(current_target, preset.styles[current_target])
        item.Text[1] = "示例字幕 Aa 123" if family or rgb is not None else "—"
        font = {"PixelSize": 16}
        if family:
            font["Family"] = family
        try:
            item.Font[1] = ui.Font(font)
        except (AttributeError, RuntimeError, TypeError):
            if family:
                item.Text[1] = family
        red, green, blue = rgb if rgb is not None else (237, 243, 255)
        item.TextColor[1] = {"R": red / 255, "G": green / 255, "B": blue / 255, "A": 1.0}

    def selected_attributes():
        if widgets["apply_all"].Checked:
            return None
        return {attribute for attribute in STYLE_ATTRIBUTES if widgets["apply_" + attribute].Checked}

    def update_buttons():
        _, preset = selected_preset()
        native = text_mode()
        ready = bool(project and project.GetCurrentTimeline()) if native else bool(timelines and widgets["track"].CurrentIndex >= 0)
        widgets["timeline"].Enabled = bool(timelines) and not native
        widgets["track"].Enabled = bool(timelines) and not native
        widgets["save"].Text = "替换所选预设" if preset else ("保存文本样式" if native else "保存轨道样式")
        widgets["new"].Enabled = not load_error
        widgets["apply"].Text = "在副本套用样式" if native else "套用并覆盖时间线"
        widgets["save"].Enabled = ready and not load_error
        widgets["rename"].Enabled = preset is not None and not load_error
        widgets["delete"].Enabled = preset is not None and not load_error
        widgets["delete"].Text = "确认删除" if pending_delete else "删除预设"
        widgets["cancel_delete"].Visible = pending_delete is not None
        widgets["apply_to_text"].Visible = not native
        widgets["apply_to_text"].Enabled = bool(not native and project and project.GetCurrentTimeline()
                                                and preset and not load_error)
        color = widgets["apply_color"]
        color.Enabled = bool(native and preset and "text" in preset.styles)
        if not color.Enabled:
            color.Checked = False
        attributes = selected_attributes()
        widgets["apply"].Enabled = ready and preset is not None and not load_error and (
            attributes is None or bool(attributes)
        )

    def whole_preset_changed(_):
        if widgets["apply_all"].Checked:
            for attribute in STYLE_ATTRIBUTES:
                widgets["apply_" + attribute].Checked = False
        update_buttons()

    def attribute_changed(_):
        widgets["apply_all"].Checked = False
        update_buttons()

    def update_preview():
        _, preset = selected_preset()
        if not preset:
            widgets["preview"].Text = "选择一个预设，查看字体和字色。"
            return
        family, rgb = style_preview(current_target, preset.styles[current_target])
        if not family and rgb is None:
            widgets["preview"].Text = "此预设没有可预览的字体或字色。"
            return
        font_attr = f"font-family: '{family}';" if re.fullmatch(r"[\w .+()-]+", family) else ""
        color = "#{:02X}{:02X}{:02X}".format(*rgb) if rgb is not None else ""
        color_attr = f"color: {color};" if color else ""
        color_label = (f' &nbsp; <span style="background-color: {color};">&nbsp;&nbsp;&nbsp;</span>'
                       f' &nbsp; {color}' if color else "")
        widgets["preview"].Text = (
            f'<span style="{font_attr}{color_attr} font-size: 19px;">示例字幕 Aa 123</span>'
            f' &nbsp; <span style="color: #c7d8f3;">{escape(family)}</span>{color_label}'
        )

    def preset_changed(event):
        nonlocal selected_name, pending_delete
        if rebuilding_list:
            return
        item = (event or {}).get("item") or chooser.CurrentItem()
        if not item or not hasattr(item, "Text"):
            return
        name = item.Text[0]
        if name == selected_name or not any(preset.name == name and current_target in preset.styles for preset in presets):
            return
        had_pending_delete = pending_delete is not None
        pending_delete = None
        selected_name = name
        widgets["name"].Text = name
        update_preview()
        update_buttons()
        if had_pending_delete:
            set_panel_status(status, "已取消删除。")

    def refresh_presets(name=None):
        nonlocal selected_name, rebuilding_list, pending_delete
        rebuilding_list = True
        pending_delete = None
        kind = current_target
        visible = [item for item in presets if kind in item.styles]
        selected_name = name if any(item.name == name for item in visible) else None
        try:
            chooser.Clear()
            for preset in visible:
                item = chooser.NewItem()
                item.Text[0] = preset.name
                update_row_sample(item, preset)
                item.Text[2] = TARGET_NAMES[kind]
                chooser.AddTopLevelItem(item)
                if preset.name == selected_name:
                    try:
                        chooser.SetCurrentItem(item)
                    except (AttributeError, RuntimeError, TypeError):
                        item.Selected = True
        finally:
            rebuilding_list = False
        widgets["name"].Text = selected_name or ""
        widgets["count"].Text = f"{TARGET_NAMES[kind]}预设 · {len(visible)}"
        update_preview()
        update_buttons()

    def new_preset(_):
        refresh_presets()
        set_panel_status(status, "输入预设名称，再保存当前目标的样式。")

    def cancel_delete(_):
        nonlocal pending_delete
        pending_delete = None
        update_buttons()
        set_panel_status(status, "已取消删除。")

    def delete_preset(_):
        nonlocal presets, pending_delete
        index, preset = selected_preset()
        if not preset or load_error:
            return
        if pending_delete != preset.name:
            pending_delete = preset.name
            update_buttons()
            set_panel_status(status, f"删除 {TARGET_NAMES[current_target]}预设「{preset.name}」？")
            return
        try:
            remaining = without_preset_style(presets, index, current_target)
            presets = write_shared_presets(path, subtitle_path, presets, remaining)
            refresh_presets()
            set_panel_status(status, f"已删除预设「{preset.name}」。", "success")
        except Exception as error:
            pending_delete = None
            update_buttons()
            set_panel_status(status, f"删除失败：{error}", "error")

    def refresh_tracks(_):
        chooser = widgets["track"]
        chooser.Clear()
        if timelines and 0 <= widgets["timeline"].CurrentIndex < len(timelines):
            timeline = timelines[widgets["timeline"].CurrentIndex]
            for index in range(1, timeline.GetTrackCount("subtitle") + 1):
                chooser.AddItem(f"ST{index} · {timeline.GetTrackName('subtitle', index)}")
        else:
            chooser.AddItem("没有字幕轨")

    def live_project():
        active = manager.GetCurrentProject()
        previous_id = project.GetUniqueId() if project else None
        active_id = active.GetUniqueId() if active else None
        if active_id != previous_id:
            refresh_project(None)
            raise ValueError("已刷新到当前项目。请核对目标和预设，再执行操作。")
        if not active:
            raise ValueError("请打开 Resolve 项目。")
        return active

    def selected_target():
        live_project()
        timeline_index, track = widgets["timeline"].CurrentIndex, widgets["track"].CurrentIndex + 1
        if not 0 <= timeline_index < len(timelines) or not 1 <= track <= timelines[timeline_index].GetTrackCount("subtitle"):
            raise ValueError("请选择当前项目中的字幕轨。")
        return timeline_index, track

    def save_preset(_):
        nonlocal presets, pending_delete
        pending_delete = None
        try:
            index, preset = selected_preset()
            name = preset.name if preset else widgets["name"].Text.strip()
            if not name:
                raise ValueError("请输入样式名称。")
            if text_mode():
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                style = read_selected_title_style(resolve_app, current_timeline, target)
            else:
                timeline_index, track = selected_target()
                style = capture_style(resolve_app, timelines[timeline_index], track)
            replacement = SharedPreset(name, {current_target: style})
            presets, name = store_shared_preset(path, subtitle_path, presets, index, replacement)
            refresh_presets(name)
            set_panel_status(status, f"已保存样式「{name}」。", "success")
        except Exception as error:
            set_panel_status(status, f"保存失败：{error}", "error")
        finally:
            update_buttons()

    def rename_preset(_):
        nonlocal presets, pending_delete
        pending_delete = None
        try:
            index, preset = selected_preset()
            if not preset:
                raise ValueError("请先选择要重命名的样式。")
            name = widgets["name"].Text.strip()
            replacement = SharedPreset(name, {current_target: preset.styles[current_target]})
            presets, name = store_shared_preset(path, subtitle_path, presets, index, replacement)
            refresh_presets(name)
            set_panel_status(status, f"已重命名为「{name}」。", "success")
        except Exception as error:
            set_panel_status(status, f"重命名失败：{error}", "error")
        finally:
            update_buttons()

    def apply_preset(_, *, to_text=False):
        nonlocal pending_delete
        pending_delete = None
        widgets["apply"].Enabled = False
        try:
            _, preset = selected_preset()
            if not preset:
                raise ValueError("请先选择要套用的样式。")
            kind = current_target
            style = Preset(preset.name, preset.styles[kind], kind)
            attributes = None if to_text else selected_attributes()
            if attributes == set():
                raise ValueError("请至少勾选一项套用属性。")
            if text_mode() or to_text:
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                applied, fields = apply_selected_title_style(
                    resolve_app, active, current_timeline, target, style, attributes,
                )
                message = f"已在「{applied.GetName()}」套用「{preset.name}」。"
            else:
                timeline_index, track = selected_target()
                timeline, fields = apply_style(
                    resolve_app, project, timelines[timeline_index], track, style, attributes,
                )
                timelines[timeline_index] = timeline
                message = f"已将「{preset.name}」套用到「{timeline.GetName()}」的 ST{track}。"
            if fields:
                message += " 已套用" + "、".join(fields) + "。"
            set_panel_status(status, message, "success")
        except Exception as error:
            set_panel_status(status, f"套用失败：{error}", "error")
        finally:
            update_buttons()

    def refresh_target():
        widgets["target_hint"].Text = (
            "在剪辑页选中一条普通「文本」标题。"
            if text_mode() else "选择要保存或套用样式的 SRT 字幕轨。"
        )
        update_preview()
        update_buttons()
        if load_error:
            set_panel_status(status, f"无法读取预设：{load_error}", "error")
        elif text_mode():
            set_panel_status(status, "选中普通「文本」标题后，可以保存样式或在时间线副本套用预设。")
        elif not timelines:
            set_panel_status(status, "当前项目没有含字幕轨的时间线。")
        else:
            set_panel_status(status, "套用 SRT 预设会覆盖目标时间线。也可以把选中的预设套用到副本中的普通文本。")

    def select_target(kind):
        nonlocal current_target
        widgets["target_subtitle"].Checked = kind == "subtitle"
        widgets["target_text"].Checked = kind == "text"
        if current_target != kind:
            current_target = kind
            refresh_presets()
            refresh_target()

    def refresh_project(_):
        nonlocal project, timelines, presets, load_error
        active = manager.GetCurrentProject()
        current = active.GetCurrentTimeline() if active else None
        next_timelines = []
        if active:
            for index in range(1, active.GetTimelineCount() + 1):
                timeline = active.GetTimelineByIndex(index)
                if timeline and timeline.GetTrackCount("subtitle"):
                    next_timelines.append(timeline)
        project, timelines = active, next_timelines
        widgets["active_project"].Text = f"当前项目：{project.GetName()}" if project else "当前未打开项目"

        chooser = widgets["timeline"]
        chooser.Clear()
        for timeline in timelines:
            chooser.AddItem(timeline.GetName())
        if timelines and current:
            chooser.CurrentIndex = next((i for i, timeline in enumerate(timelines)
                                         if timeline.GetUniqueId() == current.GetUniqueId()), 0)
        if not timelines:
            chooser.AddItem("没有含字幕轨的时间线")
        refresh_tracks(None)
        try:
            presets, load_error = load_shared_presets(path, subtitle_path), ""
        except (OSError, ValueError) as error:
            presets, load_error = [], str(error)
        refresh_presets(selected_name)
        refresh_target()

    window.On["refresh_project"].Clicked = refresh_project
    def close(_):
        try:
            save_window_position(position_path, window.Geometry)
        except (AttributeError, KeyError, OSError, OverflowError, TypeError, ValueError) as error:
            print(f"DaFenQi 未能保存窗口位置：{error}")
        finally:
            dispatcher.ExitLoop()

    window.On[WINDOW_ID].Close = close
    window.On["target_subtitle"].Clicked = lambda _: select_target("subtitle")
    window.On["target_text"].Clicked = lambda _: select_target("text")
    window.On["close"].Clicked = close
    window.On["timeline"].CurrentIndexChanged = refresh_tracks
    window.On["presets"].CurrentItemChanged = preset_changed
    window.On["presets"].ItemClicked = preset_changed
    window.On["new"].Clicked = new_preset
    window.On["delete"].Clicked = delete_preset
    window.On["cancel_delete"].Clicked = cancel_delete
    window.On["save"].Clicked = save_preset
    window.On["rename"].Clicked = rename_preset
    window.On["apply_all"].Clicked = whole_preset_changed
    for attribute in STYLE_ATTRIBUTES:
        window.On["apply_" + attribute].Clicked = attribute_changed
    window.On["apply"].Clicked = apply_preset
    window.On["apply_to_text"].Clicked = lambda event: apply_preset(event, to_text=True)
    refresh_project(None)
    window.Show()
    try:
        dispatcher.RunLoop()
    finally:
        window.Hide()
        assets.cleanup()


if all(name in globals() for name in ("resolve", "fusion", "bmd")):
    show_panel(resolve, fusion, bmd)
