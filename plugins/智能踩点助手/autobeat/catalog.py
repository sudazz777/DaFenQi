"""Local music tagging with a Chinese vocabulary for browsing stock music."""

from __future__ import annotations

import os
import re
from pathlib import Path

MODEL_DIRECTORY = "clap-catalog"
CATEGORIES = {"genre": "曲风", "mood": "情绪", "instrument": "乐器"}
TAG_PROMPTS = {
    "genre": {
        "原声": "acoustic music with natural unplugged instruments",
        "氛围音乐": "ambient music, spacious atmospheric soundscapes",
        "布鲁斯": "blues music with blues harmony and phrasing",
        "儿童音乐": "playful children's music for young kids",
        "电影配乐": "cinematic orchestral soundtrack, dramatic film score or trailer music",
        "古典": "classical music in the classical instrumental tradition",
        "商务配乐": "corporate background music for a business presentation",
        "乡村": "country music with a country band and twangy guitars",
        "电子": "electronic music with electronic beats and synthesizers",
        "奇幻": "fantasy soundtrack with magical and whimsical orchestration",
        "民谣": "folk music with a traditional acoustic arrangement",
        "放克": "funk music with a syncopated bass and drums groove",
        "嘻哈": "hip hop music, a rap beat with sampled grooves",
        "节日": "festive holiday music for a seasonal celebration",
        "独立音乐": "indie music with an alternative independent band sound",
        "爵士": "jazz music with improvised melodies and jazz harmony",
        "拉丁": "Latin music with Latin dance rhythms and percussion",
        "低保真与休闲节拍": "lo-fi chillhop with relaxed dusty beats",
        "休闲沙龙": "lounge music, smooth relaxed hotel background music",
        "流行": "mainstream pop music with catchy melodic hooks",
        "雷鬼": "reggae music with a skanking offbeat rhythm",
        "复古": "retro music with a distinctly vintage production style",
        "摇滚": "rock music with electric guitars and a live rock band",
        "唱作人": "singer-songwriter music with an intimate lead vocal",
        "灵魂乐与节奏布鲁斯": "soul and R&B music with expressive vocals and a soulful groove",
        "世界音乐": "world music with traditional regional instruments and rhythms",
        "敬拜音乐": "worship music, a devotional song for worship",
    },
    "mood": {
        "振奋": "uplifting, inspiring and motivational music",
        "史诗": "epic, grand and heroic music",
        "强劲": "powerful, forceful music with a driving impact",
        "激动人心": "exciting and thrilling music building anticipation",
        "快乐": "happy, cheerful and bright music",
        "诙谐": "funny, comedic music with a quirky sense of humor",
        "无忧无虑": "carefree, breezy and easygoing music",
        "充满希望": "hopeful, optimistic and encouraging music",
        "爱意": "romantic, affectionate and tender music",
        "俏皮": "playful, lighthearted and mischievous music",
        "律动": "groovy music with a pronounced rhythmic feel",
        "性感": "sexy, sensual and sultry music",
        "平静": "peaceful, calm and relaxing music",
        "神秘": "mysterious, enigmatic and suspenseful music",
        "严肃": "serious, sober and restrained music",
        "戏剧性": "dramatic and emotionally intense music",
        "愤怒": "angry, aggressive and hostile music",
        "紧张": "tense, suspenseful and anxious music",
        "悲伤": "sad, sorrowful and melancholic music",
        "恐怖": "scary, eerie horror music",
        "暗黑": "dark, ominous and brooding music",
    },
    "instrument": {
        "原声鼓": "acoustic drums played on a live drum kit",
        "木吉他": "strummed or fingerpicked acoustic guitar",
        "和声": "backing vocals or distinct vocal harmonies",
        "贝斯": "an audible bass guitar or strong bass line",
        "钟铃": "bells, chimes or tubular bells",
        "铜管": "brass instruments such as trumpet, trombone or French horn",
        "拍手与响指": "rhythmic handclaps or finger snaps",
        "电吉他": "electric guitar riffs or chords",
        "电子鼓": "programmed electronic drums or drum machine beats",
        "民族乐器": "traditional ethnic instruments",
        "键盘": "electronic keyboard or electric piano",
        "曼陀林与尤克里里": "mandolin or ukulele",
        "管弦乐队": "a symphony orchestra with combined orchestral sections",
        "铺底音色": "sustained synth pads underneath the other instruments",
        "打击乐": "audible percussion instruments",
        "钢琴": "an audible acoustic piano melody or piano chords",
        "特殊管乐器": "unusual wind instruments, such as an ocarina or didgeridoo",
        "弦乐": "bowed orchestral strings such as violin, viola and cello",
        "合成器": "audible electronic synthesizer sounds",
        "有人声": "clearly audible human singing vocals",
        "口哨": "a human whistling melody",
        "木管": "woodwind instruments such as flute, clarinet or oboe",
    },
}

METADATA_GENRES = {
    "acoustic": "原声", "ambient": "氛围音乐", "blues": "布鲁斯", "children": "儿童音乐",
    "cinematic": "电影配乐", "film score": "电影配乐", "soundtrack": "电影配乐",
    "classical": "古典", "corporate": "商务配乐", "country": "乡村", "electronic": "电子",
    "fantasy": "奇幻", "folk": "民谣", "funk": "放克", "hip hop": "嘻哈", "hip-hop": "嘻哈",
    "holiday": "节日", "indie": "独立音乐", "jazz": "爵士", "latin": "拉丁",
    "lo-fi": "低保真与休闲节拍", "lofi & chill beats": "低保真与休闲节拍", "lounge": "休闲沙龙",
    "pop": "流行", "reggae": "雷鬼", "retro": "复古", "rock": "摇滚",
    "singer-songwriter": "唱作人", "soul": "灵魂乐与节奏布鲁斯", "r&b": "灵魂乐与节奏布鲁斯",
    "world": "世界音乐", "worship": "敬拜音乐",
}


def metadata_genres(value):
    tags = []
    for part in re.split(r"[,;/、，；]", value):
        name = part.strip().casefold()
        label = METADATA_GENRES.get(name, name)
        if label in TAG_PROMPTS["genre"] and label not in tags:
            tags.append(label)
    return tags[:2]


def rank_tags(scores):
    """Report a small number of sufficiently close matches in each group."""
    import numpy as np

    matched = {}
    start = 0
    for group, choices in TAG_PROMPTS.items():
        names = tuple(choices)
        values = scores[start:start + len(names)]
        start += len(names)
        confidence = values.max()
        margin = {"genre": 0.032, "mood": 0.065, "instrument": 0.045}[group]
        limit = max(0.18, confidence - margin)
        ranked = np.argsort(-values, kind="stable")
        matched[group] = [names[index] for index in ranked if values[index] >= limit][:3]
    return matched


def classify_audio(audio: Path, model_path: Path):
    import numpy as np
    import soundfile as sf
    import torch
    import torch.nn.functional as F
    from scipy.signal import resample_poly
    from transformers import ClapModel, ClapProcessor

    with sf.SoundFile(audio) as source:
        # Decoded analysis audio is fixed at 44.1 kHz. CLAP expects 48 kHz.
        if source.samplerate != 44100:
            raise ValueError("音乐标签需要 44.1 kHz 的解码音频。")
        window = min(source.frames, 441000)
        if window == 0:
            return {}
        chunks = []
        for start in np.linspace(0, source.frames - window, min(4, max(1, source.frames // window)), dtype=int):
            source.seek(int(start))
            samples = source.read(window, dtype="float32", always_2d=True).mean(axis=1)
            chunks.append(samples)
    rms = np.array([np.sqrt(np.mean(chunk ** 2)) for chunk in chunks])
    inputs = [resample_poly(chunk, 160, 147) for chunk, level in zip(chunks, rms)
              if level >= max(0.0005, 0.15 * rms.max())]
    if not inputs:
        return {}

    captions = [f"Music featuring {prompt}." if group == "instrument" else f"This is {prompt}."
                for group, choices in TAG_PROMPTS.items() for prompt in choices.values()]
    torch.set_num_threads(min(4, os.cpu_count() or 1))
    processor = ClapProcessor.from_pretrained(model_path, local_files_only=True)
    model = ClapModel.from_pretrained(model_path, local_files_only=True, use_safetensors=False, weights_only=True).eval()
    audio_inputs = processor.feature_extractor(inputs, sampling_rate=48000, return_tensors="pt")
    text_inputs = processor.tokenizer(captions, padding=True, return_tensors="pt")
    with torch.inference_mode():
        result = model(**audio_inputs, **text_inputs)
        scores = F.normalize(result.audio_embeds) @ F.normalize(result.text_embeds).T
    return rank_tags(scores.mean(dim=0).numpy())
