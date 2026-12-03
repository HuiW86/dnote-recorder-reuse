"""Generate short tones and synthetic transcripts for the native #189 regression."""

import argparse
import json
import math
import struct
import wave
from pathlib import Path


def write_wave(path, duration, frequency):
    rate = 16_000
    samples = bytearray()
    for index in range(duration * rate):
        sample = int(2000 * math.sin(2 * math.pi * frequency * index / rate))
        samples.extend(struct.pack("<h", sample))
    with wave.open(str(path), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(rate)
        audio.writeframes(samples)


def main(root, transcript_only, expired_dictation):
    library = root / "data/RevivePod/Demo/Recordings"
    files = root / "fixtures"
    library.mkdir(parents=True, exist_ok=True)
    files.mkdir(parents=True, exist_ok=True)
    entries = [
        {
            "id": 101, "title": "测试会议：展台筹备", "date": 817_929_400,
            "duration": 16, "origin": "Mac · 麦克风", "scene": "meeting",
            "transcript": "周五下午三点交展台确认单。",
            "segments": [{"start": 6, "text": "周五下午三点交展台确认单。"}],
            "summary": "周五下午三点前确认展台。", "tags": ["展台"],
        },
        {
            "id": 102, "title": "测试播客：潮汐灯塔", "date": 817_929_300,
            "duration": 18, "origin": "测试播客平台", "scene": "interview",
            "source": "https://example.invalid/podcast-test",
            "transcript": "潮汐灯塔会在傍晚亮起来。",
            "segments": [{"start": 7, "text": "潮汐灯塔会在傍晚亮起来。"}],
            "summary": "本期介绍潮汐灯塔。", "tags": ["城市声音"],
            "sections": [{"heading": "要点", "items": ["潮汐灯塔的位置", "潮汐灯塔的历史"]}],
            "todos": [{"id": "F131479B-CF05-4D17-A366-41E2C9D699DC", "text": "回听灯塔播客", "done": False}],
        },
    ]
    for entry in entries:
        write_wave(library / f"{entry['id']}.wav", entry["duration"], 330 + entry["id"])
        entry["size"] = entry["duration"] * 32_000
        entry["downloaded"] = True
        if transcript_only:
            entry.pop("summary")
    if expired_dictation:
        entries.append({
            "id": 103, "title": "测试口述：旧录音笔记", "origin": "语音输入",
            "date": 817_929_290, "duration": 4, "downloaded": True, "textOnly": True,
            "transcript": "这条口述的原声已到期。",
            "segments": [{"start": 0, "text": "这条口述的原声已到期。"}],
        })
    (library / "library.json").write_text(
        json.dumps(entries, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    write_wave(files / "UI测试导入.wav", 10, 520)
    write_wave(files / "索引失败测试.wav", 10, 520)
    (files / "UI测试坏音频.wav").write_bytes(b"invalid WAV fixture\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fresh_test_root", type=Path)
    parser.add_argument("--transcript-only", action="store_true")
    parser.add_argument("--expired-dictation", action="store_true")
    options = parser.parse_args()
    if options.fresh_test_root.exists():
        parser.error("Choose a new directory for the disposable test library.")
    main(options.fresh_test_root, options.transcript_only, options.expired_dictation)
