"""Save and apply native DaVinci Resolve subtitle-track styles."""

from base64 import b64decode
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


NATIVE_EFFECTS = {48, 16, 56, 4}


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


def title_effect_records(blob):
    if len(blob) < 9 or blob[:4] != b"\0\0\0\x02" or int.from_bytes(blob[4:8], "big") != len(blob) - 8:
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
            or suffix[:2] != b"\x01\0" or struct.unpack_from("<I", suffix, 2)[0] != len(suffix) - 2):
        raise ValueError("此标题含有不受支持的格式分段。")
    text = document[41:end - 4]
    text.decode("utf-16-le")
    return end, text


def with_title_text(effect, text):
    rich, wrapper, value, document = rich_document(effect)
    end, _ = text_span(document)
    updated_doc = (document[:33] + struct.pack("<II", len(text) + 14, len(text) + 4)
                   + text + document[end - 4:])
    updated_value = replace_message(value, 8, updated_doc)
    updated_wrapper = replace_message(wrapper, 1, updated_value)
    updated_rich = replace_message(rich, 3, updated_wrapper)
    return b"".join(encode_message(field, updated_rich) if field == 9 and value == rich else raw
                    for field, value, raw in message_fields(effect))


def title_effect_blob(records):
    from compression import zstd

    payload = b"\x81" + zstd.compress(b"".join(records))
    return struct.pack(">II", 2, len(payload)) + payload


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
    result = []
    for field, value, raw in records:
        key = checked_value(value, 1) if field == 1 else None
        if key in NATIVE_EFFECTS:
            if key in replacement:
                result.append(encode_message(1, replacement.pop(key)))
        else:
            result.append(raw)
    result.extend(encode_message(1, value) for value in replacement.values())
    return title_effect_blob(result)


def read_title_blob(resolve_app, timeline, target, path):
    export_timeline(resolve_app, timeline, path)
    with ZipFile(path) as archive:
        return bytes.fromhex(native_title_xml(archive, target)[3])


def write_title_archive(source, destination, target, style):
    with ZipFile(source) as original:
        path, data, clip_id, original_hex = native_title_xml(original, target)
        blob = apply_title_blob(bytes.fromhex(original_hex), style)
        tag = rb'<Sm2TiGenerator\s+DbId="' + re.escape(clip_id.encode("ascii")) + rb'"\s*>'
        pattern = rb"(" + tag + rb"(?:(?!</Sm2TiGenerator>).)*?<EffectFiltersBA>\s*)" + re.escape(
            original_hex.strip().encode("ascii")) + rb"(\s*</EffectFiltersBA>)"
        changed, count = re.subn(pattern, lambda match: match[1] + blob.hex().encode("ascii") + match[2],
                                 data, flags=re.DOTALL)
        if count != 1:
            raise ValueError("无法安全地定位选中标题的样式字段。")
        with ZipFile(destination, "w") as result:
            for entry in original.infolist():
                result.writestr(entry, changed if entry.filename == path else original.read(entry))
    return blob


def read_selected_title_style(resolve_app, timeline, target):
    with TemporaryDirectory(prefix="resolve-capture-text-style-") as directory:
        return capture_title_style(read_title_blob(resolve_app, timeline, target, Path(directory) / "title.drt"))


def apply_selected_title_style(resolve_app, project, timeline, target, preset):
    if not preset.style:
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
            intended = write_title_archive(source, output, target, preset.style)
            candidate = pool.ImportTimelineFromFile(str(output))
            if not candidate or candidate.GetUniqueId() == timeline.GetUniqueId():
                candidate = None
                raise ValueError("Resolve 没有生成独立的结果时间线。")
            if not project.SetCurrentTimeline(candidate) or timeline_signature(candidate) != signature:
                raise ValueError("结果时间线的轨道或片段校验未通过。")
            actual = read_title_blob(resolve_app, candidate, target, folder / "verified.drt")
            if title_effect_records(actual)[1] != title_effect_records(intended)[1]:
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
            return candidate
    except Exception:
        project.SetCurrentTimeline(previous)
        if candidate:
            pool.DeleteTimelines([candidate])
        raise


PANEL_STYLE = """
QWidget { background-color: #191f2c; color: #edf3ff; font-size: 13px; }
QDialog, QMainWindow {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #2b3c57, stop:0.55 #222a3a, stop:1 #171c28);
}
QLabel { background: transparent; border: none; }
QComboBox, QLineEdit, QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #394860, stop:1 #2a3549);
    border: 1px solid #4b5d79;
    border-radius: 10px;
    padding: 6px 12px;
    min-height: 19px;
}
QComboBox:hover, QLineEdit:focus, QPushButton:hover { border-color: #88a4d2; }
QPushButton:pressed { background: #222c40; }
QComboBox:disabled, QLineEdit:disabled, QPushButton:disabled {
    color: #8290a7;
    background: #263042;
    border-color: #3d4b62;
}
QComboBox { padding-right: 12px; }
QComboBox::drop-down {
    subcontrol-origin: border;
    subcontrol-position: top right;
    width: 28px;
    margin: 2px 2px 2px 0;
    border: none;
    background-color: rgba(38, 51, 74, 64);
    border-top-right-radius: 8px;
    border-bottom-right-radius: 8px;
}
QComboBox::down-arrow {
    image: url("@COMBO_ARROW@");
    width: 14px;
    height: 10px;
}
QComboBox QAbstractItemView {
    background: #29364d;
    color: #edf3ff;
    selection-background-color: #395b94;
}
"""
HEADING_STYLE = "font-size: 22px; font-weight: bold; color: #f1f6ff;"
CAPTION_STYLE = "color: #afbed5;"
SECTION_STYLE = "color: #bed3f4; font-weight: bold;"
PRIMARY_STYLE = """
QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #5188e9, stop:1 #325fc1);
    border-color: #6a9af1; border-radius: 12px; color: #ffffff; font-weight: bold;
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
    return PANEL_STYLE.replace("@COMBO_ARROW@", arrow.as_posix())


def set_panel_status(widget, message, kind="ready"):
    background, border, foreground = STATUS_COLORS[kind]
    widget.StyleSheet = (
        f"QTextEdit {{ background: {background}; border: 1px solid {border}; "
        f"border-radius: 10px; padding: 6px 8px; color: {foreground}; }}"
    )
    widget.PlainText = message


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
    path = subtitle_path
    presets, load_error = [], ""

    assets = TemporaryDirectory(prefix="dafenqi-ui-")
    window = dispatcher.AddWindow(
        {"ID": WINDOW_ID, "WindowTitle": "字幕样式预设",
         "Geometry": [200, 180, 630, 555], "MinimumSize": [550, 510],
         "StyleSheet": panel_style(assets.name)},
        ui.VGroup({"Spacing": 10}, [
            ui.Label({"Text": "字幕样式预设", "StyleSheet": HEADING_STYLE, "Weight": 0}),
            ui.Label({"Text": "预设保存在本机，可在不同项目中重复使用。",
                      "StyleSheet": CAPTION_STYLE, "WordWrap": True, "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"ID": "active_project", "TextFormat": "PlainText", "StyleSheet": CAPTION_STYLE}),
                ui.Button({"ID": "refresh_project", "Text": "刷新项目", "Weight": 0}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "样式类型", "MinimumSize": [68, 0], "Weight": 0,
                          "StyleSheet": SECTION_STYLE}),
                ui.ComboBox({"ID": "mode"}),
            ]),
            ui.Label({"ID": "target_hint", "WordWrap": True, "StyleSheet": CAPTION_STYLE,
                      "MinimumSize": [0, 34], "Weight": 0}),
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
            ui.TextEdit({"ID": "status", "ReadOnly": True,
                         "MinimumSize": [0, 70], "MaximumSize": [16777215, 96], "Weight": 0}),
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
    widgets["mode"].AddItem("字幕轨")
    widgets["mode"].AddItem("普通文本")

    def text_mode():
        return widgets["mode"].CurrentIndex == 1

    def selected_preset():
        index = widgets["preset"].CurrentIndex - 1
        return (index, presets[index]) if 0 <= index < len(presets) else (len(presets), None)

    def update_buttons():
        _, preset = selected_preset()
        native = text_mode()
        ready = bool(project and project.GetCurrentTimeline()) if native else bool(timelines)
        widgets["timeline"].Enabled = bool(timelines) and not native
        widgets["track"].Enabled = bool(timelines) and not native
        widgets["save"].Text = "替换所选预设" if preset else ("保存文本样式" if native else "保存轨道样式")
        widgets["apply"].Text = "在副本套用样式" if native else "套用并覆盖时间线"
        widgets["save"].Enabled = ready and not load_error
        widgets["rename"].Enabled = preset is not None and not load_error
        widgets["apply"].Enabled = ready and preset is not None and not load_error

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
        nonlocal presets
        try:
            index, preset = selected_preset()
            name = preset.name if preset else widgets["name"].Text.strip()
            if not name:
                raise ValueError("请输入样式名称。")
            if preset is None and len(presets) == LIMIT:
                raise ValueError("已保存 10 个样式。可选择一个预设并替换它。")
            if text_mode():
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                style = read_selected_title_style(resolve_app, current_timeline, target)
            else:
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
            if text_mode():
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                applied = apply_selected_title_style(resolve_app, active, current_timeline, target, preset)
                set_panel_status(status, f"已在「{applied.GetName()}」套用「{preset.name}」。可回原线比较。", "success")
            else:
                timeline_index, track = selected_target()
                timeline = apply_style(resolve_app, project, timelines[timeline_index], track, preset)
                timelines[timeline_index] = timeline
                set_panel_status(status, f"已将「{preset.name}」套用到「{timeline.GetName()}」的 ST{track}。",
                                 "success")
        except Exception as error:
            set_panel_status(status, f"套用失败：{error}", "error")
        finally:
            update_buttons()

    def mode_changed(_):
        nonlocal path, presets, load_error
        next_path = subtitle_path.with_name("native-text-styles.json") if text_mode() else subtitle_path
        _, previous_preset = selected_preset()
        keep_name = previous_preset.name if next_path == path and previous_preset else None
        path = next_path
        try:
            presets, load_error = load_presets(path), ""
        except (OSError, ValueError) as error:
            presets, load_error = [], str(error)
        widgets["target_hint"].Text = (
            "请在剪辑页恰好选中一条普通文本。文本与字幕轨使用独立预设。"
            if text_mode() else "从下方选择时间线和字幕轨。"
        )
        selected = next((i for i, preset in enumerate(presets, 1) if preset.name == keep_name), 0)
        refresh_presets(selected)
        if load_error:
            set_panel_status(status, f"无法读取预设：{load_error}", "error")
        elif text_mode():
            set_panel_status(status, "可保存当前文本的样式，或在时间线副本给选中的普通文本套用已有样式。")
        elif not timelines:
            set_panel_status(status, "当前项目没有含字幕轨的时间线。请打开相应项目后重新运行。")
        else:
            set_panel_status(status, "选好字幕轨后可保存样式，或选择已有预设套用到该轨。")

    def refresh_project(_):
        nonlocal project, timelines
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
        mode_changed(None)

    window.On["refresh_project"].Clicked = refresh_project
    window.On[WINDOW_ID].Close = lambda _: dispatcher.ExitLoop()
    window.On["mode"].CurrentIndexChanged = mode_changed
    window.On["close"].Clicked = lambda _: dispatcher.ExitLoop()
    window.On["timeline"].CurrentIndexChanged = refresh_tracks
    window.On["preset"].CurrentIndexChanged = preset_changed
    window.On["save"].Clicked = save_preset
    window.On["rename"].Clicked = rename_preset
    window.On["apply"].Clicked = apply_preset
    refresh_project(None)
    window.Show()
    try:
        dispatcher.RunLoop()
    finally:
        window.Hide()
        assets.cleanup()


if all(name in globals() for name in ("resolve", "fusion", "bmd")):
    show_panel(resolve, fusion, bmd)
