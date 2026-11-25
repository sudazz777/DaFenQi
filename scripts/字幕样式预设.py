"""Save and apply native DaVinci Resolve subtitle-track styles."""

from base64 import b64decode
from dataclasses import dataclass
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


TARGET_NAMES = {"subtitle": "字幕轨", "text": "普通文本"}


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
    if any(other != index and item.name.casefold() == name.casefold() for other, item in enumerate(presets)):
        raise ValueError("已有同名样式，请输入另一个名称。")
    if load_shared_presets(path, legacy_subtitle_path) != presets:
        raise ValueError("预设已在另一处更新，请点「刷新项目」后重试。")
    updated = list(presets)
    updated[index:index + 1] = [SharedPreset(name, preset.styles)]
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
            style, fields = preset.style, []
            if preset.source_kind == "text":
                with ZipFile(exported) as archive:
                    target_style = track_style(archive_track(archive, index)[3])
                style, fields = convert_style(style, "text", target_style, "subtitle")
            write_styled_archive(exported, styled, index, style)
            if not pool.SetCurrentFolder(destination_bin):
                raise ValueError("无法打开目标时间线所在的媒体池文件夹。")
            candidate = pool.ImportTimelineFromFile(str(styled))
            if not candidate or not project.SetCurrentTimeline(candidate):
                raise ValueError("Resolve 无法打开套用样式的时间线。")
            if timeline_signature(candidate) != expected:
                raise ValueError("套用样式后的轨道或片段校验未通过。")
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


STYLE_SECTIONS = {56: ("描边", 4), 16: ("阴影", 2)}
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
            or suffix[:2] != b"\x01\0" or struct.unpack_from("<I", suffix, 2)[0] != len(suffix) - 2):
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
    updated_value = replace_message(value, 8, document)
    updated_wrapper = replace_message(wrapper, 1, updated_value)
    updated_rich = replace_message(rich, 3, updated_wrapper)
    return b"".join(encode_message(field, updated_rich) if field == 9 and value == rich else raw
                    for field, value, raw in message_fields(effect))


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


def convert_style(source_blob, source_kind, target_blob, target_kind):
    if not target_blob:
        raise ValueError("目标还没有可转换的样式。请在检查器设置并保存一个字体后再套用。")
    if not source_blob:
        raise ValueError("该预设没有可转换的样式。请保存显式设置了字体的样式。")
    try:
        _, source_effects = effect_records(source_blob)
        records, target_effects = effect_records(target_blob)
        effect_id = PRIMARY_EFFECT[target_kind]
        source = source_effects[PRIMARY_EFFECT[source_kind]]
        target = target_effects[effect_id]
        updated = with_style_font(target, target_kind, read_style_font(source, source_kind))
        fields = ["字体"]
        source_position, target_position = effect_parameter(source, 17), effect_parameter(updated, 17)
        if source_position and target_position:
            style_position(target_position)
            updated = with_parameter_value(updated, target_position, 7, style_position(source_position))
            fields.append("位置")
        replacements = {effect_id: updated}
        for section_id, (label, text_selector) in STYLE_SECTIONS.items():
            source_section = source_effects.get(section_id)
            target_section = target_effects.get(section_id)
            if source_section is None and target_section is None:
                continue
            replacements[section_id] = convert_section(source_section, target_section, target_kind,
                                                       label, text_selector)
            fields.append(label)
    except (KeyError, TypeError, ValueError, struct.error) as error:
        raise ValueError(f"无法在两种样式之间转换。{error}") from error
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
            style, fields = preset.style, []
            if preset.source_kind == "subtitle":
                with ZipFile(source) as archive:
                    target_style = bytes.fromhex(native_title_xml(archive, target)[3])
                converted, fields = convert_style(style, "subtitle", target_style, "text")
                style = capture_title_style(converted)
            intended = write_title_archive(source, output, target, style)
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
            return candidate, fields
    except Exception:
        project.SetCurrentTimeline(previous)
        if candidate:
            pool.DeleteTimelines([candidate])
        raise


PANEL_STYLE = """
QWidget { color: #f2efff; font-size: 13px; }
[objectName="@WINDOW_ID@"], QDialog, QMainWindow {
    background: qradialgradient(cx:0.14, cy:0.28, radius:1.03, fx:0.09, fy:0.24,
        stop:0 #602893, stop:0.20 #4f2584, stop:0.46 #35256c, stop:0.73 #23234f, stop:1 #171733);
}
QLabel { background: transparent; border: none; }
QComboBox, QLineEdit, QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
        stop:0 rgba(224, 204, 255, 56), stop:0.30 rgba(169, 142, 249, 40),
        stop:1 rgba(27, 18, 58, 133));
    border: 1px solid rgba(188, 153, 249, 111);
    border-top-color: rgba(219, 191, 255, 150);
    border-radius: 10px;
    padding: 5px 11px;
    min-height: 19px;
}
QComboBox:hover, QPushButton:hover { border-color: #a58edb; }
QLineEdit:focus, QComboBox:focus, QPushButton:focus { border-color: #bfadfc; }
QPushButton:pressed { background: #332453; }
QComboBox:disabled, QLineEdit:disabled, QPushButton:disabled {
    color: #c0b7d5;
    background: rgba(34, 29, 57, 144);
    border-color: #5c5277;
}
QComboBox { padding-right: 37px; }
QComboBox::drop-down {
    subcontrol-origin: border;
    subcontrol-position: top right;
    width: 28px;
    margin: 2px 2px 2px 0;
    border: none;
    background: rgba(165, 138, 231, 53);
    border-top-right-radius: 8px;
    border-bottom-right-radius: 8px;
}
QComboBox::drop-down:disabled { background: rgba(104, 88, 144, 82); }
QComboBox::down-arrow { image: url("@COMBO_ARROW@"); width: 14px; height: 10px; }
QComboBox QAbstractItemView {
    background: #30234d;
    color: #f1ecff;
    selection-background-color: #684b9e;
    selection-color: #ffffff;
}
QTreeWidget {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1,
        stop:0 rgba(47, 27, 88, 159), stop:1 rgba(23, 21, 52, 194));
    alternate-background-color: rgba(151, 127, 217, 25);
    border: 1px solid rgba(184, 154, 235, 115);
    border-top-color: rgba(213, 181, 255, 151);
    border-radius: 12px;
    padding: 4px;
    outline: 0;
}
QTreeWidget::item { min-height: 30px; padding: 3px 7px; border: none; }
QTreeWidget::item:hover { background: #473568; }
QTreeWidget::item:selected, QTreeWidget::item:selected:!active {
    background: #6740a0;
    color: #ffffff;
}
QScrollBar:vertical, QScrollBar:horizontal {
    background: rgba(29, 22, 52, 156);
    border: none;
    border-radius: 4px;
    margin: 0;
}
QScrollBar:vertical { width: 8px; }
QScrollBar:horizontal { height: 8px; }
QScrollBar::handle { background: #8069a8; border-radius: 4px; }
QScrollBar::handle:hover { background: #a98bdb; }
QScrollBar::handle:vertical { min-height: 24px; }
QScrollBar::handle:horizontal { min-width: 24px; }
QScrollBar::add-line, QScrollBar::sub-line { width: 0; height: 0; }
QScrollBar::add-page, QScrollBar::sub-page { background: transparent; }
QTreeWidget QHeaderView::section {
    padding: 6px 7px;
    color: #e5daff;
    background: #46316e;
    border: none;
    border-bottom: 1px solid #746197;
}
"""
HEADING_STYLE = "font-size: 24px; font-weight: bold; color: #faf6ff;"
CAPTION_STYLE = "color: #ddcfef;"
SECTION_STYLE = "color: #e9ddff; font-weight: bold;"
PREVIEW_STYLE = """
QLabel {
    color: #fcf8ff;
    border: 1px solid rgba(211, 160, 255, 130);
    border-top-color: rgba(232, 194, 255, 156);
    border-radius: 11px;
    padding: 7px 10px;
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0,
        stop:0 rgba(147, 68, 224, 145), stop:0.65 rgba(89, 66, 174, 126),
        stop:1 rgba(54, 58, 117, 167));
}
"""
PRIMARY_STYLE = """
QPushButton {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #7e49be, stop:1 #4856ad);
    border-color: #a286da; border-radius: 11px; color: #ffffff; font-weight: bold;
}
QPushButton:hover { background: #7550b3; }
QPushButton:pressed { background: #593b8b; }
QPushButton:disabled { background: #352c50; border-color: #655882; color: #c3b7da; }
"""
STATUS_COLORS = {
    "ready": ("#33284b", "#705a95", "#eadcff"),
    "success": ("#263f42", "#51817d", "#c6f4e2"),
    "error": ("#482c49", "#8f5b82", "#ffdcf1"),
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
    rebuilding_list = False

    assets = TemporaryDirectory(prefix="dafenqi-ui-")
    window = dispatcher.AddWindow(
        {"ID": WINDOW_ID, "WindowTitle": "字幕样式预设",
         "Geometry": [200, 180, 690, 650], "MinimumSize": [560, 570],
         "StyleSheet": panel_style(assets.name)},
        ui.VGroup({"Spacing": 8}, [
            ui.Label({"Text": "字幕样式预设", "StyleSheet": HEADING_STYLE, "Weight": 0}),
            ui.Label({"Text": "在不同项目中，为字幕轨和普通文本套用同一套预设。",
                      "StyleSheet": CAPTION_STYLE, "WordWrap": True, "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"ID": "active_project", "TextFormat": "PlainText", "StyleSheet": CAPTION_STYLE}),
                ui.Button({"ID": "refresh_project", "Text": "刷新项目", "Weight": 0}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "套用目标", "MinimumSize": [68, 0], "Weight": 0,
                          "StyleSheet": SECTION_STYLE}),
                ui.ComboBox({"ID": "mode"}),
            ]),
            ui.Label({"ID": "target_hint", "WordWrap": True, "StyleSheet": CAPTION_STYLE,
                      "MinimumSize": [0, 20], "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "时间线", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "timeline", "Enabled": bool(timelines)}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "轨道", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "track", "Enabled": bool(timelines)}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Label({"ID": "count", "StyleSheet": SECTION_STYLE}),
                ui.Button({"ID": "new", "Text": "新建预设", "Weight": 0}),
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
            ui.TextEdit({"ID": "status", "ReadOnly": True,
                         "MinimumSize": [0, 58], "MaximumSize": [16777215, 96], "Weight": 0}),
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

    chooser = widgets["presets"]
    header = chooser.NewItem()
    for column, title in enumerate(("预设名称", "样例", "来源")):
        header.Text[column] = title
    chooser.SetHeaderItem(header)
    for column, width in enumerate((183, 200, 132)):
        chooser.ColumnWidth[column] = width

    def target_kind():
        return "text" if text_mode() else "subtitle"

    def selected_preset():
        return next(((index, preset) for index, preset in enumerate(presets) if preset.name == selected_name),
                    (len(presets), None))

    def preview_font(preset, kind=None):
        kind = kind if kind in preset.styles else next(iter(preset.styles))
        try:
            _, effects = effect_records(preset.styles[kind])
            return read_style_font(effects[PRIMARY_EFFECT[kind]], kind)
        except (ImportError, KeyError, TypeError, ValueError, struct.error):
            return ""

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
        widgets["apply"].Enabled = ready and preset is not None and not load_error

    def update_preview():
        _, preset = selected_preset()
        if not preset:
            widgets["preview"].Text = "选择一个预设，查看字体样例。"
            return
        family = preview_font(preset, target_kind())
        if not family:
            widgets["preview"].Text = "此预设没有可预览的字体。"
            return
        font_attr = f"font-family: '{family}';" if re.fullmatch(r"[\w .+()-]+", family) else ""
        widgets["preview"].Text = (
            f'<span style="{font_attr} font-size: 19px;">示例字幕 Aa 123</span>'
            f' &nbsp; <span style="color: #e3d3ff;">{escape(family)}</span>'
        )

    def preset_changed(event):
        nonlocal selected_name
        if rebuilding_list:
            return
        item = (event or {}).get("item") or chooser.CurrentItem()
        if not item or not hasattr(item, "Text"):
            return
        name = item.Text[0]
        if name == selected_name or not any(preset.name == name for preset in presets):
            return
        selected_name = name
        widgets["name"].Text = name
        update_preview()
        update_buttons()

    def refresh_presets(name=None):
        nonlocal selected_name, rebuilding_list
        rebuilding_list = True
        selected_name = name if any(item.name == name for item in presets) else None
        try:
            chooser.Clear()
            for preset in presets:
                item = chooser.NewItem()
                item.Text[0] = preset.name
                family = preview_font(preset)
                item.Text[1] = "示例字幕 Aa 123" if family else "—"
                item.Text[2] = "、".join(TARGET_NAMES[kind] for kind in TARGET_NAMES if kind in preset.styles)
                if family:
                    try:
                        item.Font[1] = ui.Font({"Family": family, "PixelSize": 16})
                    except (AttributeError, RuntimeError, TypeError):
                        item.Text[1] = family
                chooser.AddTopLevelItem(item)
                if preset.name == selected_name:
                    try:
                        chooser.SetCurrentItem(item)
                    except (AttributeError, RuntimeError, TypeError):
                        item.Selected = True
        finally:
            rebuilding_list = False
        widgets["name"].Text = selected_name or ""
        widgets["count"].Text = f"共用预设 · {len(presets)}"
        update_preview()
        update_buttons()

    def new_preset(_):
        refresh_presets()
        set_panel_status(status, "输入预设名称，再保存当前目标的样式。")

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
            if text_mode():
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                style = read_selected_title_style(resolve_app, current_timeline, target)
            else:
                timeline_index, track = selected_target()
                style = capture_style(resolve_app, timelines[timeline_index], track)
            replacement = SharedPreset(name, {target_kind(): style})
            presets = store_shared_preset(path, subtitle_path, presets, index, replacement)
            refresh_presets(name)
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
            presets = store_shared_preset(path, subtitle_path, presets, index, SharedPreset(name, preset.styles))
            refresh_presets(name)
            set_panel_status(status, f"已重命名为「{name}」。", "success")
        except Exception as error:
            set_panel_status(status, f"重命名失败：{error}", "error")

    def apply_preset(_):
        widgets["apply"].Enabled = False
        try:
            _, preset = selected_preset()
            if not preset:
                raise ValueError("请先选择要套用的样式。")
            kind = target_kind()
            source_kind = kind if kind in preset.styles else next(iter(preset.styles))
            style = Preset(preset.name, preset.styles[source_kind], source_kind)
            if text_mode():
                active = live_project()
                current_timeline = active.GetCurrentTimeline()
                target = native_title_target(resolve_app, current_timeline)
                applied, fields = apply_selected_title_style(resolve_app, active, current_timeline, target, style)
                message = f"已在「{applied.GetName()}」套用「{preset.name}」。"
            else:
                timeline_index, track = selected_target()
                timeline, fields = apply_style(resolve_app, project, timelines[timeline_index], track, style)
                timelines[timeline_index] = timeline
                message = f"已将「{preset.name}」套用到「{timeline.GetName()}」的 ST{track}。"
            if fields:
                message += " 跨类型转换：" + "、".join(fields) + "。"
            set_panel_status(status, message, "success")
        except Exception as error:
            set_panel_status(status, f"套用失败：{error}", "error")
        finally:
            update_buttons()

    def mode_changed(_):
        widgets["target_hint"].Text = (
            "在剪辑页选中一条普通「文本」标题。"
            if text_mode() else "选择要保存或套用样式的字幕轨。"
        )
        update_preview()
        update_buttons()
        if load_error:
            set_panel_status(status, f"无法读取预设：{load_error}", "error")
        elif text_mode():
            set_panel_status(status, "可在时间线副本套用预设。跨类型可套用字体、描边、阴影及可读取的位置。")
        elif not timelines:
            set_panel_status(status, "当前项目没有含字幕轨的时间线。")
        else:
            set_panel_status(status, "跨类型可套用字体、描边、阴影及可读取的位置。套用字幕轨样式会覆盖目标时间线。")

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
        mode_changed(None)

    window.On["refresh_project"].Clicked = refresh_project
    window.On[WINDOW_ID].Close = lambda _: dispatcher.ExitLoop()
    window.On["mode"].CurrentIndexChanged = mode_changed
    window.On["close"].Clicked = lambda _: dispatcher.ExitLoop()
    window.On["timeline"].CurrentIndexChanged = refresh_tracks
    window.On["presets"].CurrentItemChanged = preset_changed
    window.On["presets"].ItemClicked = preset_changed
    window.On["new"].Clicked = new_preset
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
