# DaFenQi Plugin Version: 1.0.1
"""Convert timeline subtitles to native DaVinci Resolve Text titles."""

from base64 import b64decode
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory
from uuid import uuid4
from xml.etree import ElementTree as ET
from zipfile import ZipFile
import re
import struct


TITLE_UID = ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"
WINDOW_ID = "com.srt-to-basic-text.panel"
XML_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]")
EFFECT_FIELD_NAME = "EffectFiltersBA".encode("utf-16-be")
EFFECT_FIELD = struct.pack(">I", len(EFFECT_FIELD_NAME)) + EFFECT_FIELD_NAME
QUALIFIED_DRT_TAG = re.compile(rb"(</?)([A-Za-z_][\w.-]*(?:::[A-Za-z_][\w.-]*)+)(?=[\s/>])")
FRACTIONAL_RATES = {
    "23.976": Fraction(24000, 1001), "23.98": Fraction(24000, 1001),
    "29.97": Fraction(30000, 1001), "47.952": Fraction(48000, 1001),
    "59.94": Fraction(60000, 1001), "95.904": Fraction(96000, 1001),
    "119.88": Fraction(120000, 1001),
}


@dataclass(frozen=True)
class Clip:
    start: int
    end: int
    text: str


@dataclass(frozen=True)
class Format:
    rate: Fraction
    width: int
    height: int
    start: int
    drop_frame: bool


def format_for(timeline):
    settings = timeline.GetSettings()
    rate_label = str(settings["timelineFrameRate"]).split()[0]
    rate = FRACTIONAL_RATES.get(rate_label, Fraction(rate_label))
    return Format(
        rate, int(settings["timelineResolutionWidth"]), int(settings["timelineResolutionHeight"]),
        int(timeline.GetStartFrame()),
        str(settings.get("timelineDropFrameTimecode")) == "1" or ";" in timeline.GetStartTimecode(),
    )


def write_timeline(path, name, settings, clips, style):
    def time(frames):
        value = frames / settings.rate
        return f"{value.numerator}/{value.denominator}s"

    duration = max(clip.end for clip in clips)
    xml = ET.Element("fcpxml", version="1.9")
    resources = ET.SubElement(xml, "resources")
    ET.SubElement(resources, "format", id="r1", name="FFVideoFormatRateUndefined",
                  frameDuration=time(1), width=str(settings.width), height=str(settings.height))
    ET.SubElement(resources, "effect", id="r2", name="Basic Title", uid=TITLE_UID)
    library = ET.SubElement(xml, "library")
    event = ET.SubElement(library, "event", name=name)
    project = ET.SubElement(event, "project", name=name)
    sequence = ET.SubElement(project, "sequence", format="r1", duration=time(duration),
                             tcStart=time(settings.start), tcFormat="DF" if settings.drop_frame else "NDF")
    spine = ET.SubElement(sequence, "spine")
    last_end = 0
    for index, clip in enumerate(clips, start=1):
        if clip.start > last_end:
            ET.SubElement(spine, "gap", name="Gap", offset=time(settings.start + last_end),
                          start="0s", duration=time(clip.start - last_end))
        title = ET.SubElement(spine, "title", name=f"SRT {index}", ref="r2", start="0s",
                              offset=time(settings.start + clip.start), duration=time(clip.end - clip.start))
        text = ET.SubElement(title, "text")
        style_id = f"ts{index}"
        ET.SubElement(text, "text-style", ref=style_id).text = clip.text
        style_def = ET.SubElement(title, "text-style-def", id=style_id)
        ET.SubElement(style_def, "text-style", style)
        last_end = clip.end
    path.write_bytes(b'<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n' + ET.tostring(xml, encoding="utf-8"))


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
        wire = key % 8
        if wire == 0:
            value, cursor = read_varint(data, cursor)
        elif wire in (1, 2, 5):
            length, cursor = read_varint(data, cursor) if wire == 2 else (8 if wire == 1 else 4, cursor)
            value = data[cursor:cursor + length]
            cursor += length
        else:
            raise ValueError("不支持此版本的 Resolve 标题参数。")
        yield key // 8, value, data[begin:cursor]


def message_type(data):
    return next((value for field, value, _ in message_fields(data) if field == 1), None)


def encode_message(field, value):
    return encode_varint(field * 8 + 2) + encode_varint(len(value)) + value


def read_effects(container):
    blob = bytes.fromhex(container or "")
    if not blob:
        return {}
    if blob[:4] != b"\0\0\0\x02":
        field = blob.find(EFFECT_FIELD)
        if field < 0:
            return {}
        header = field + len(EFFECT_FIELD)
        if len(blob) < header + 9 or blob[header:header + 5] != b"\0\0\0\x0c\0":
            raise ValueError("无法读取 Resolve 字幕轨的样式字段。")
        start = header + 9
        size = struct.unpack_from(">I", blob, header + 5)[0]
        blob = blob[start:start + size]
    if len(blob) < 9 or int.from_bytes(blob[4:8], "big") != len(blob) - 8:
        raise ValueError("Resolve 字幕样式数据不完整。")
    data = blob[9:]
    if blob[8] == 0x81 and data.startswith(b"\x28\xb5\x2f\xfd"):
        from compression import zstd
        data = zstd.decompress(data)
    elif blob[8] != 0x80:
        raise ValueError("该字幕样式的存储格式暂不支持。")
    return {message_type(value): value for field, value, _ in message_fields(data) if field == 1}


def effect_parameters(data):
    return {message_type(value): value for field, value, _ in message_fields(data) if field == 9 and value}


def message_value(data, number):
    return next(value for field, value, _ in message_fields(data) if number == field)


def replace_message(data, number, replacement):
    return b"".join(encode_message(field, replacement) if field == number else raw
                    for field, _, raw in message_fields(data))


def subtitle_rgba(params):
    if 6 not in params:
        return None
    color = message_value(message_value(message_value(params[6], 3), 1), 6)
    if len(color) != 11 or color[0] != 1:
        raise ValueError("无法读取原字幕轨的字色。")
    alpha, red, green, blue, _ = struct.unpack_from(">5H", color, 1)
    return tuple(round(channel / 257) for channel in (red, green, blue, alpha))


def color_in_title_document(document, rgba):
    if len(document) < 41 or document[30:33] != b"\x38\x04\0":
        raise ValueError("无法写入普通文本的字色。")
    run = 41 + struct.unpack_from("<I", document, 37)[0]
    if (len(document) < run + 6 or document[run:run + 2] not in (b"\x01\0", b"\x04\x01")
            or struct.unpack_from("<I", document, run + 2)[0] != len(document) - run - 2):
        raise ValueError("无法确认生成标题的字色位置。")
    matches = list(re.finditer(rb"\x12\0\0\0#\0(?:[0-9a-fA-F]\0){6}", document[run + 6:]))
    if len(matches) != 1:
        raise ValueError("无法确认生成标题的字色字段。")
    start = run + 6 + matches[0].start()
    end = run + 6 + matches[0].end()
    red, green, blue, alpha = rgba
    color = f"#{red:02x}{green:02x}{blue:02x}".encode("utf-16-le")
    tail = document[end:]
    if alpha != 255:
        if len(tail) != 8 or tail[:4] != struct.pack("<f", 1.0):
            raise ValueError("无法写入普通文本的字色透明度。")
        tail = struct.pack("<f", alpha / 255) + tail[4:]
    return document[:start + 4] + color + tail


def color_in_title_rich_text(rich, rgba):
    records = []
    for field, wrapper, raw in message_fields(rich):
        if field in (3, 4):
            value = message_value(wrapper, 1)
            document = color_in_title_document(message_value(value, 8), rgba)
            updated = replace_message(wrapper, 1, replace_message(value, 8, document))
            raw = encode_message(field, updated)
        records.append(raw)
    return b"".join(records)


def inherited_subtitle_text(rich):
    if rich is None:
        return None
    doc = message_value(message_value(message_value(rich, 3), 1), 8)
    inherited_run = bytes.fromhex(
        "010039000000160000004f00700065006e002000530061006e00730000006842001200000023006600660066006600660066000000803ffcfb0e03"
    )
    if len(doc) < 41 or doc[30:33] != b"\x38\x04\x00":
        return None
    block_size, text_size = struct.unpack_from("<II", doc, 33)
    end = 41 + text_size
    if block_size != text_size + 10 or doc[end:] != inherited_run or doc[end - 4:end] != b"\x02\x00\x00\x00":
        return None
    return doc[41:end - 4].decode("utf-16-le")


def track_title_style(effects):
    # A subtitle track stores the selected font as a serialized QFont. Its
    # untouched Inspector size is 58. Per-cue rich text carries its own size.
    params = effect_parameters(effects.get(136, b""))
    font, weight, italic = ".AppleSystemUIFont", 50, False
    if 18 in params:
        fields = message_value(message_value(message_value(params[18], 3), 1), 3).decode().split(",")
        font, weight, italic = fields[0], int(fields[4]), fields[5] in ("1", "2")
    style = {
        "font": font.strip(), "fontSize": "58", "fontColor": "1 1 1 1", "alignment": "center",
        "bold": "1" if weight >= (600 if weight >= 100 else 63) else "0",
        "italic": "1" if italic else "0",
        "strokeColor": "0 0 0 1", "strokeWidth": "1", "lineSpacing": "0",
    }
    stroke = effect_parameters(effects.get(56, b"")).get(24, b"")
    explicit_width = next((value for field, value, _ in message_fields(stroke) if field == 3), None)
    if explicit_width is not None:
        width = message_value(message_value(explicit_width, 1), 1) / 2
        style["strokeWidth"] = f"{width:g}"
    return style


def native_title_effects(track_effects, cue_effects, rich_override, donor_effects):
    from compression import zstd

    track = effect_parameters(track_effects.get(136, b""))
    donor = donor_effects[48]
    rich = effect_parameters(donor)[15]
    if rich_override is not None:
        # Subtitle and Text use the same rich document format with different
        # parameter IDs. Copy the document, including all character runs.
        _, cursor = read_varint(rich_override, 0)
        _, cursor = read_varint(rich_override, cursor)
        rich = b"\x08\x0f" + rich_override[cursor:]
    elif (rgba := subtitle_rgba(track)) is not None:
        # Resolve's FCPXML importer creates the title but ignores fontColor.
        rich = color_in_title_rich_text(rich, rgba)
    title = [raw for field, _, raw in message_fields(donor) if field not in (7, 9)]
    title.append(b"\x38\x00")
    title.append(encode_message(9, rich))
    title.extend(encode_message(9, value) for key, value in track.items() if key not in (6, 18))
    effects = [encode_message(1, b"".join(title))]
    for kind, flags in ((16, 2), (56, 4), (4, 8), (2, 16)):
        source = cue_effects.get(kind, track_effects.get(kind))
        if source is not None:
            fields = list(message_fields(source))
            # Text has its own enabled section IDs for shadow, stroke,
            # background and compositing.
            data = fields[0][2] + b"\x38" + encode_varint(flags)
            data += b"".join(raw for field, _, raw in fields[1:] if field != 7)
            effects.append(encode_message(1, data))
    compressed = b"\x81" + zstd.compress(b"".join(effects))
    return (b"\0\0\0\x02" + len(compressed).to_bytes(4, "big") + compressed).hex()


def archive_sequence(archive):
    names = [name for name in archive.namelist() if name.startswith("SeqContainer/") and name.endswith(".xml")]
    if len(names) != 1:
        raise ValueError("无法读取这条时间线的 Resolve 归档结构。")
    path = names[0]
    data = archive.read(path)
    # Resolve writes C++ type names into DRT XML tags, which XML parsers reject.
    readable = QUALIFIED_DRT_TAG.sub(lambda tag: tag[1] + tag[2].replace(b"::", b"__"), data)
    try:
        return path, data, ET.fromstring(readable)
    except ET.ParseError as error:
        line, column = error.position
        raise ValueError(f"Resolve 时间线归档的 XML 无法解析（第 {line} 行，第 {column} 列）。") from error


def append_title_tracks(source_drt, donor_drt, destination, subtitle_index, source_path,
                        sequence_id, track_effects, cues):
    with ZipFile(source_drt) as source, ZipFile(donor_drt) as donor, ZipFile(destination, "w") as output:
        _, donor_data, donor_sequence = archive_sequence(donor)
        donor_names = {tag[2].replace(b"::", b"__"): tag[2] for tag in QUALIFIED_DRT_TAG.finditer(donor_data)}
        added = []
        imported_spans = set()
        for node in donor_sequence.findall("VideoTrackVec/Element"):
            clips = node.findall("Sm2TiTrack/Items/Element/Sm2TiGenerator")
            if not clips:
                continue
            for clip in clips:
                if clip.findtext("PrettyType") != "Rich":
                    raise ValueError("生成的片段缺少普通「文本」参数。")
                start = int(clip.findtext("Start"))
                span = (start, start + int(clip.findtext("Duration")))
                if span not in cues or span in imported_spans:
                    raise ValueError("生成的标题出现意外或重复的起止帧。")
                effects = clip.find("EffectFiltersBA")
                cue_effects, rich_override = cues[span]
                effects.text = native_title_effects(track_effects, cue_effects, rich_override, read_effects(effects.text))
                imported_spans.add(span)
            node.find("Sm2TiTrack/Sequence").text = sequence_id
            suffix = f" {len(added) + 1}" if added else ""
            node.find("Sm2TiTrack/UserDefinedName").text = f"ST{subtitle_index} 普通文本{suffix}"
            serialized = ET.tostring(node, encoding="utf-8")
            if donor_names:
                serialized = re.sub(rb"(</?)([A-Za-z_][\w.-]*)(?=[\s/>])",
                                    lambda tag: tag[1] + donor_names.get(tag[2], tag[2]), serialized)
            added.append(serialized)
        if not added or imported_spans != cues.keys():
            raise ValueError("字幕归档里的文字数量与生成的标题不一致。")
        for entry in source.infolist():
            data = source.read(entry)
            if entry.filename == source_path:
                tracks = b"\n".join(added)
                if b"</VideoTrackVec>" in data:
                    data = data.replace(b"</VideoTrackVec>", tracks + b"\n</VideoTrackVec>", 1)
                elif b"<VideoTrackVec/>" in data:
                    data = data.replace(b"<VideoTrackVec/>", b"<VideoTrackVec>" + tracks + b"</VideoTrackVec>", 1)
                else:
                    raise ValueError("找不到可写入的 Resolve 视频轨。")
            output.writestr(entry, data)
        return len(added)


def find_timeline_bin(folder, media_id):
    if any(item.GetUniqueId() == media_id for item in folder.GetClipList() or []):
        return folder
    for child in folder.GetSubFolderList() or []:
        found = find_timeline_bin(child, media_id)
        if found:
            return found
    return None


def check_timeline_dependencies(project, source_id, media_id, source_name):
    if project.IsRenderingInProgress():
        raise ValueError("当前项目正在渲染，请在渲染结束后转换。")
    if any(job.get("TimelineName") == source_name for job in project.GetRenderJobList() or []):
        raise ValueError(f"渲染队列中有「{source_name}」的任务，请先移除该任务，再转换字幕。")
    for index in range(1, project.GetTimelineCount() + 1):
        timeline = project.GetTimelineByIndex(index)
        if timeline.GetUniqueId() == source_id:
            continue
        for kind in ("video", "audio"):
            for track in range(1, timeline.GetTrackCount(kind) + 1):
                for item in timeline.GetItemListInTrack(kind, track) or []:
                    media = item.GetMediaPoolItem()
                    if media and media.GetUniqueId() == media_id:
                        raise ValueError(f"「{timeline.GetName()}」正在引用「{source_name}」，无法替换原时间线。")


def timeline_contains(project, timeline_id):
    return any(project.GetTimelineByIndex(i).GetUniqueId() == timeline_id
               for i in range(1, project.GetTimelineCount() + 1))


def track_signature(timeline, kind, index):
    clips = []
    for item in timeline.GetItemListInTrack(kind, index) or []:
        media = item.GetMediaPoolItem()
        clips.append((item.GetName(), item.GetStart(), item.GetEnd(), item.GetSourceStartFrame(),
                      item.GetSourceEndFrame(), item.GetClipEnabled(), media.GetUniqueId() if media else None))
    return (timeline.GetTrackName(kind, index), timeline.GetIsTrackLocked(kind, index),
            timeline.GetIsTrackEnabled(kind, index), sorted(clips, key=repr))


def verify_overlay(source, output, tracks, markers, expected_spans, added_tracks):
    source_videos = source.GetTrackCount("video")
    if output.GetTrackCount("video") != source_videos + added_tracks:
        raise ValueError("生成的普通文本轨数量与预期不同。")
    if format_for(source) != format_for(output):
        raise ValueError("生成的时间线格式与原时间线不同。")
    for kind in ("video", "audio", "subtitle"):
        count = source.GetTrackCount(kind)
        if kind != "video" and output.GetTrackCount(kind) != count:
            raise ValueError("生成的时间线缺少原有音频轨或字幕轨。")
        for index in range(1, count + 1):
            if tracks[kind, index] != track_signature(output, kind, index):
                raise ValueError(f"生成的时间线中，原有轨道或片段发生变化（{kind} {index}）。")
    if markers != (output.GetMarkers() or {}):
        raise ValueError("生成的时间线中，原有标记发生变化。")
    actual = []
    for track in range(source_videos + 1, source_videos + added_tracks + 1):
        for item in output.GetItemListInTrack("video", track) or []:
            if item.GetFusionCompCount() or item.GetMediaPoolItem():
                raise ValueError("Resolve 没有将字幕导入为普通「文本」标题。")
            actual.append((item.GetStart(), item.GetEnd()))
    if sorted(actual) != sorted(expected_spans):
        raise ValueError("生成的普通文本与原字幕的起止帧不同。")


def selected_subtitle_spans(timeline):
    tracks = {}
    for item in timeline.GetSelectedClips() or []:
        position = item.GetPosition() or {}
        if position.get("trackType") == "subtitle":
            tracks.setdefault(int(position["trackIndex"]), set()).add((item.GetStart(), item.GetEnd()))
    if len(tracks) > 1:
        raise ValueError("请一次只选同一条字幕轨上的字幕。")
    return next(iter(tracks.items()), None)


def hide_source_subtitles(output, track, clip_spans, track_enabled):
    if clip_spans:
        clips = [item for item in output.GetItemListInTrack("subtitle", track) or []
                 if (item.GetStart(), item.GetEnd()) in clip_spans and item.GetClipEnabled()]
        if clips:
            was_locked = output.GetIsTrackLocked("subtitle", track)
            if was_locked and not output.SetTrackLock("subtitle", track, False):
                raise ValueError("无法临时解锁结果时间线的字幕轨。")
            try:
                for item in clips:
                    item.SetClipEnabled(False)
                    if item.GetClipEnabled():
                        raise ValueError("无法隐藏已转换的字幕片段。")
            finally:
                if was_locked and not output.SetTrackLock("subtitle", track, True):
                    raise ValueError("无法恢复结果时间线的字幕轨锁定状态。")
    if output.GetIsTrackEnabled("subtitle", track) != track_enabled:
        output.SetTrackEnable("subtitle", track, track_enabled)
        if output.GetIsTrackEnabled("subtitle", track) != track_enabled:
            raise ValueError("无法设置结果时间线的字幕轨显示状态。")


def convert_subtitle_track(resolve_app, subtitle_index, *, selected_only=False):
    project = resolve_app.GetProjectManager().GetCurrentProject()
    source = project.GetCurrentTimeline() if project else None
    if not source:
        raise ValueError("请先打开有字幕轨的时间线。")
    if selected_only:
        selection = selected_subtitle_spans(source)
        if not selection:
            raise ValueError("请先在剪辑页选中至少一条字幕。")
        subtitle_index, selected_spans = selection
    if not 1 <= subtitle_index <= source.GetTrackCount("subtitle"):
        raise ValueError("请打开有字幕轨的时间线，并选择要转换的字幕轨。")
    items = source.GetItemListInTrack("subtitle", subtitle_index) or []
    if not items:
        raise ValueError(f"ST{subtitle_index} 没有字幕片段。")
    if selected_only:
        items = [item for item in items if (item.GetStart(), item.GetEnd()) in selected_spans]
        if len(items) != len(selected_spans):
            raise ValueError("选中的字幕已变化，请重新选择后重试。")
    expected_spans = {(item.GetStart(), item.GetEnd()) for item in items}
    track_enabled = selected_only and source.GetIsTrackEnabled("subtitle", subtitle_index)
    settings = format_for(source)
    clips = sorted((Clip(item.GetStart() - settings.start, item.GetEnd() - settings.start, item.GetName())
                    for item in items), key=lambda clip: clip.start)
    if any(not clip.text.strip() or XML_CONTROL.search(clip.text) for clip in clips):
        raise ValueError("字幕轨包含空白片段或无法写入普通标题的字符。")
    if any(first.end > second.start for first, second in zip(clips, clips[1:])):
        raise ValueError("所选字幕轨包含互相重叠的片段。")
    pool = project.GetMediaPool()
    source_name = source.GetName()
    source_id = source.GetUniqueId()
    media = source.GetMediaPoolItem()
    if not media:
        raise ValueError("在媒体池中找不到原时间线。")
    media_id = media.GetUniqueId()
    check_timeline_dependencies(project, source_id, media_id, source_name)
    destination_bin = find_timeline_bin(pool.GetRootFolder(), media_id)
    if not destination_bin:
        raise ValueError("找不到原时间线所在的媒体池文件夹。")
    previous_bin = pool.GetCurrentFolder()
    original_timecode = source.GetCurrentTimecode()
    markers = source.GetMarkers() or {}
    marks = source.GetMarkInOut() or {}
    tracks = {(kind, index): track_signature(source, kind, index)
              for kind in ("video", "audio", "subtitle")
              for index in range(1, source.GetTrackCount(kind) + 1)}
    first_track = source.GetTrackCount("video") + 1
    suffix = uuid4().hex[:12]
    candidate_name = f"普通文本校验-{suffix}"
    backup_name = f"普通文本待替换-{suffix}"
    donor = output = None
    replacement_started = False
    try:
        with TemporaryDirectory(prefix="resolve-subtitle-track-") as folder:
            folder = Path(folder)
            source_drt = folder / "source.drt"
            if not source.Export(str(source_drt), resolve_app.EXPORT_DRT, resolve_app.EXPORT_NONE):
                raise ValueError("无法读取当前时间线的字幕样式。")
            with ZipFile(source_drt) as archive:
                source_path, _, sequence = archive_sequence(archive)
                track = sequence.findall("SubtitleTrackVec/Element/Sm2TiTrack")[subtitle_index - 1]
                sequence_id = sequence.findtext("VideoTrackVec/Element/Sm2TiTrack/Sequence") or track.findtext("Sequence")
                track_effects = read_effects(track.findtext("FieldsBlob"))
                style = track_title_style(track_effects)
                cues = {}
                overrides = {}
                for item in track.findall("Items/Element/Sm2TiGenerator"):
                    start = int(item.findtext("Start"))
                    span = (start, start + int(item.findtext("Duration")))
                    if span not in expected_spans:
                        continue
                    effects = read_effects(item.findtext("EffectFiltersBA"))
                    rich = effect_parameters(effects.get(138, b"")).get(144)
                    text = inherited_subtitle_text(rich)
                    cues[span] = (effects, rich if text is None else None)
                    if text is not None:
                        overrides[start - settings.start] = text
                if expected_spans != cues.keys():
                    raise ValueError("字幕归档里的起止帧与时间线上读取的字幕不一致。")
                clips = [Clip(clip.start, clip.end, overrides.get(clip.start, clip.text)) for clip in clips]
            xml = folder / "titles.fcpxml"
            donor_name = f"普通文本转换源-{suffix}"
            write_timeline(xml, donor_name, settings, clips, style)
            donor = pool.ImportTimelineFromFile(str(xml), {"timelineName": donor_name, "importSourceClips": False})
            donor_drt = folder / "titles.drt"
            if not donor or not donor.Export(str(donor_drt), resolve_app.EXPORT_DRT, resolve_app.EXPORT_NONE):
                raise ValueError("无法生成普通「文本」片段。")
            target = folder / (candidate_name + ".drt")
            added_tracks = append_title_tracks(source_drt, donor_drt, target, subtitle_index, source_path,
                                               sequence_id, track_effects, cues)
            if not pool.SetCurrentFolder(destination_bin):
                raise ValueError("无法打开原时间线所在的媒体池文件夹。")
            candidate = pool.ImportTimelineFromFile(str(target))
            if not candidate or candidate.GetUniqueId() == source_id:
                raise ValueError("Resolve 无法创建可安全校验的转换结果。")
            output = candidate
            if not project.SetCurrentTimeline(output):
                raise ValueError("Resolve 无法打开转换结果。")
            verify_overlay(source, output, tracks, markers, expected_spans, added_tracks)
            output_media = output.GetMediaPoolItem()
            if not output_media or not any(item.GetUniqueId() == output_media.GetUniqueId()
                                           for item in destination_bin.GetClipList() or []):
                raise ValueError("转换结果没有放回原时间线所在的媒体池文件夹。")
            if marks != (output.GetMarkInOut() or {}):
                for kind in ("video", "audio"):
                    if kind in marks:
                        output.SetMarkInOut(marks[kind]["in"], marks[kind]["out"], kind)
                    else:
                        output.ClearMarkInOut(kind)
                if marks != (output.GetMarkInOut() or {}):
                    raise ValueError("无法恢复原时间线的入点和出点。")
            hide_source_subtitles(output, subtitle_index, expected_spans if selected_only else (), track_enabled)
            output.SetCurrentTimecode(original_timecode)
            if output.GetCurrentTimecode() != original_timecode:
                raise ValueError("无法恢复原时间线的播放头位置。")

        donor_id = donor.GetUniqueId()
        pool.DeleteTimelines([donor])
        if timeline_contains(project, donor_id):
            raise ValueError("无法清除临时转换源。")
        donor = None
        check_timeline_dependencies(project, source_id, media_id, source_name)
        replacement_started = True
        if not source.SetName(backup_name) or source.GetName() != backup_name:
            raise ValueError("无法为转换结果腾出原时间线名称。")
        if not output.SetName(source_name) or output.GetName() != source_name:
            raise ValueError("无法将转换结果改成原时间线名称。")
        pool.DeleteTimelines([source])
        if timeline_contains(project, source_id):
            raise ValueError("Resolve 无法删除原时间线。")
    finally:
        if not replacement_started or timeline_contains(project, source_id):
            project.SetCurrentTimeline(source)
            if output:
                if output.GetName() == source_name:
                    output.SetName(candidate_name)
                pool.DeleteTimelines([output])
            if source.GetName() != source_name:
                source.SetName(source_name)
        if donor:
            pool.DeleteTimelines([donor])
        if previous_bin:
            pool.SetCurrentFolder(previous_bin)
    active = project.GetCurrentTimeline()
    if not active or active.GetUniqueId() != output.GetUniqueId():
        project.SetCurrentTimeline(output)
    # Reapply after cleanup so the replacement opens at the original playhead.
    output.SetCurrentTimecode(original_timecode)
    return output.GetName(), len(clips), first_track, subtitle_index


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
QComboBox:focus { border-color: #9cb7e0; }
QPushButton:pressed { background: #222c40; }
QComboBox:disabled, QLineEdit:disabled, QPushButton:disabled {
    color: #8290a7;
    background: #263042;
    border-color: #3d4b62;
}
QComboBox { padding-right: 34px; }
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
    outline: 0;
    border: 1px solid #4b5d79;
    selection-background-color: #395b94;
    selection-color: #ffffff;
}
QComboBox QAbstractItemView::item { min-height: 24px; padding: 3px 7px; }
QComboBox QAbstractItemView::item:hover { background: #344664; }
QComboBox QAbstractItemView::item:selected { background: #395b94; color: #ffffff; }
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
    existing = ui.FindWindow(WINDOW_ID)
    if existing and existing.Visible:
        existing.Raise()
        return
    dispatcher = host.UIDispatcher(ui)
    manager = resolve_app.GetProjectManager()
    timeline_id = None
    track_names = None
    position_path = Path.home() / "Library" / "Application Support" / "DaFenQi" / "window-position-srt-to-plain-text.txt"
    assets = TemporaryDirectory(prefix="dafenqi-ui-")
    window = dispatcher.AddWindow(
        {"ID": WINDOW_ID, "WindowTitle": "SRT 转普通文本",
         "Geometry": window_geometry(position_path, [200, 180, 570, 350]), "MinimumSize": [500, 320],
         "StyleSheet": panel_style(assets.name)},
        ui.VGroup({"Spacing": 10}, [
            ui.Label({"Text": "SRT 转普通文本", "StyleSheet": HEADING_STYLE, "Weight": 0}),
            ui.Label({"Text": "生成可在检查器编辑的普通「文本」。校验通过后替换原时间线，并沿用原名。",
                      "StyleSheet": CAPTION_STYLE, "WordWrap": True, "Weight": 0}),
            ui.Label({"Text": "转换来源", "StyleSheet": SECTION_STYLE, "Weight": 0}),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "时间线", "MinimumSize": [68, 0], "Weight": 0}),
                ui.Label({"ID": "timeline_name", "TextFormat": "PlainText", "WordWrap": True}),
            ]),
            ui.HGroup({"Weight": 0, "Spacing": 10}, [
                ui.Label({"Text": "字幕轨", "MinimumSize": [68, 0], "Weight": 0}),
                ui.ComboBox({"ID": "track"}),
            ]),
            ui.TextEdit({"ID": "status", "ReadOnly": True,
                         "MinimumSize": [0, 70], "MaximumSize": [16777215, 96], "Weight": 0}),
            ui.VGap(0, 1),
            ui.HGroup({"Weight": 0, "Spacing": 8}, [
                ui.Button({"ID": "close", "Text": "关闭", "Weight": 0}),
                ui.HGap(0, 1),
                ui.Button({"ID": "convert_track", "Text": "转换整条字幕轨",
                           "Weight": 0}),
                ui.Button({"ID": "convert_selected", "Text": "转换选中字幕",
                           "StyleSheet": PRIMARY_STYLE, "Weight": 0}),
            ]),
        ]),
    )
    widgets = window.GetItems()
    status = widgets["status"]
    buttons = (widgets["convert_selected"], widgets["convert_track"])

    def refresh_timeline(timeline):
        nonlocal timeline_id, track_names
        widgets["timeline_name"].Text = timeline.GetName() if timeline else "请先打开一条时间线"
        current_id = timeline.GetUniqueId() if timeline else None
        names = tuple(timeline.GetTrackName("subtitle", track)
                      for track in range(1, timeline.GetTrackCount("subtitle") + 1)) if timeline else ()
        if timeline_id == current_id and track_names == names:
            return False
        timeline_id, track_names = current_id, names
        chooser = widgets["track"]
        chooser.Clear()
        for index, name in enumerate(names, 1):
            chooser.AddItem(f"ST{index} · {name}")
        if not names:
            chooser.AddItem("没有字幕轨")
        chooser.Enabled = bool(names)
        return True

    project = manager.GetCurrentProject()
    refresh_timeline(project.GetCurrentTimeline() if project else None)
    if track_names:
        set_panel_status(status, "请先在剪辑页选中字幕，再点「转换选中字幕」。也可以转换当前选定的整条字幕轨。")
    else:
        set_panel_status(status, "请打开含字幕轨的时间线，再点击转换。")

    def create_titles(selected_only):
        nonlocal timeline_id
        for button in buttons:
            button.Enabled = False
        try:
            current_project = manager.GetCurrentProject()
            current = current_project.GetCurrentTimeline() if current_project else None
            changed = refresh_timeline(current)
            if not track_names:
                raise ValueError("请先打开含字幕轨的时间线。")
            if changed and not selected_only and len(track_names) > 1:
                set_panel_status(status, "已更新为当前时间线，请选择要转换的字幕轨，再点击转换。")
                return
            name, count, first_track, subtitle_index = convert_subtitle_track(
                resolve_app, widgets["track"].CurrentIndex + 1, selected_only=selected_only,
            )
            timeline_id = current_project.GetCurrentTimeline().GetUniqueId()
            visibility = (f"已隐藏 ST{subtitle_index} 中对应的字幕片段。" if selected_only
                          else f"已隐藏整条 ST{subtitle_index}。")
            set_panel_status(status, f"已替换「{name}」，V{first_track} 生成 {count} 条普通「文本」。{visibility}",
                             "success")
        except Exception as error:
            set_panel_status(status, f"转换失败：{error}", "error")
        finally:
            for button in buttons:
                button.Enabled = True

    def close(_):
        try:
            save_window_position(position_path, window.Geometry)
        except (AttributeError, KeyError, OSError, OverflowError, TypeError, ValueError) as error:
            print(f"DaFenQi 未能保存窗口位置：{error}")
        finally:
            dispatcher.ExitLoop()

    window.On[WINDOW_ID].Close = close
    window.On["close"].Clicked = close
    window.On["convert_selected"].Clicked = lambda _: create_titles(True)
    window.On["convert_track"].Clicked = lambda _: create_titles(False)
    window.Show()
    try:
        dispatcher.RunLoop()
    finally:
        window.Hide()
        assets.cleanup()


if all(name in globals() for name in ("resolve", "fusion", "bmd")):
    show_panel(resolve, fusion, bmd)
