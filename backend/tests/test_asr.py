"""The engine interface (revive_api/asr.py): hotwords for transcription (test-spec.md T-M2-55,
ADR-015 item 9) are an optional keyword, so every existing call and engine keeps working."""

import inspect

from revive_api.asr import StandInTranscriber, Transcriber


def test_hotwords_are_an_optional_keyword_defaulting_to_none():
    for transcribe in (Transcriber.transcribe, StandInTranscriber.transcribe):
        parameter = inspect.signature(transcribe).parameters["hotwords"]
        assert parameter.kind is inspect.Parameter.KEYWORD_ONLY
        assert parameter.default == ()


async def test_stand_in_answers_the_same_with_or_without_hotwords():
    engine = StandInTranscriber()
    plain = await engine.transcribe("https://audio.example/a", "audio/ogg", "zh", True, 61_000)
    hinted = await engine.transcribe(
        "https://audio.example/a", "audio/ogg", "zh", True, 61_000, hotwords=["林晓", "聚合平台"]
    )
    assert hinted == plain
    assert await engine.transcribe("https://audio.example/a", "audio/ogg", "zh", True, 61_000, hotwords=()) == plain
