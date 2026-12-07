"""AI adjudication of recalled terms (X23, ADR-015 items 3 and 8, T-M2-56): the app's prompt and
patch rules (TermCorrector.swift). The prompt, a user message and whole adjudications are also
fixtures the app checks (test_summaries.test_prompts_match_the_fixtures_the_app_checks covers the
files; TermCorrectorTests runs term-correct-cases.json)."""

import json

from revive_api import term_correction as tc


def _patch(line, start, original, suggested, confidence="high") -> dict:
    return {"line": line, "start": start, "original": original, "suggested": suggested, "confidence": confidence}


def _reply(*patches) -> str:
    return json.dumps({"patches": list(patches)}, ensure_ascii=False)


TERMS = [
    tc.Term("领英", "term", "职场社交平台"),
    tc.Term("Claude", "term", "AI 模型", source="imported"),
    tc.Term("聚合平台", "term", source="learned"),
    tc.Term("Token", "term", source="learned", confirmed_count=1),
]
CONFIRMED = {t.canonical for t in TERMS if t.confirmed}


def test_confirmed_terms():
    for source in ("manual", "imported"):
        assert tc.Term("x", "term", source=source).confirmed
    # learned and legacy (the old 纠错词库, learned the same way) wait for one confirmation.
    for source in ("learned", "legacy"):
        assert not tc.Term("x", "term", source=source).confirmed
        assert tc.Term("x", "term", source=source, confirmed_count=1).confirmed


def test_legacy_terms_are_suggested_until_confirmed():
    lines = ["跟张经确认。"]
    spots = [tc.Spot(0, 1, "张经", ("章经",))]
    patches = tc.valid(tc.parse(_reply(_patch(0, 1, "张经", "章经"))), lines, spots)
    for count, applied in ((0, False), (1, True)):
        term = tc.Term("章经", "person", source="legacy", confirmed_count=count)
        outcome = tc.settle(lines, patches, {term.canonical} if term.confirmed else set())
        assert outcome.lines == (["跟章经确认。"] if applied else lines)
        assert (len(outcome.applied), len(outcome.suggestions)) == ((1, 0) if applied else (0, 1))


def test_sends_only_hit_lines_with_context_and_hit_terms():
    lines = [f"第{i}句没有术语。" for i in range(20)]
    lines[10] = "我们用 cloud 写方案。"
    message = tc.user_message(lines, [tc.Spot(10, 4, "cloud", ("Claude",))], TERMS)
    for index in range(20):
        assert (f'"line": {index}, "text"' in message) == (8 <= index <= 12), index
    assert '{"line": 10, "start": 4, "original": "cloud", "candidates": ["Claude"]}' in message
    assert '{"canonical": "Claude", "kind": "term", "note": "AI 模型"}' in message
    assert "领英" not in message and "聚合平台" not in message
    # Context is cut at both ends of the transcript.
    assert tc.sent_lines([tc.Spot(0, 0, "a", ("b",)), tc.Spot(3, 0, "a", ("b",))], 4) == [0, 1, 2, 3]


def test_many_hit_lines_are_split_into_requests():
    spots = [tc.Spot(i, s, "a", ("b",)) for i in range(tc.SPOT_LINES_PER_REQUEST + 1) for s in (0, 2)]
    assert [len(b) for b in tc.batches(spots)] == [2 * tc.SPOT_LINES_PER_REQUEST, 2]
    assert tc.batches([]) == []


def test_changes_only_the_place_start_names():
    lines = ["开会。", "李斌说要找李斌对一下。"]
    spots = [tc.Spot(1, 0, "李斌", ("领英",)), tc.Spot(1, 5, "李斌", ("领英",))]
    patches = tc.valid(tc.parse(_reply(_patch(1, 0, "李斌", "领英"))), lines, spots)
    outcome = tc.settle(lines, patches, CONFIRMED)
    assert outcome.lines == ["开会。", "领英说要找李斌对一下。"]
    assert outcome.applied == [tc.Patch(1, 0, "李斌", "领英", "high")] and outcome.suggestions == []


def test_drops_patches_that_do_not_hold():
    lines = ["我们用 cloud 写。", "供电局来电。"]
    spots = [tc.Spot(0, 4, "cloud", ("Claude",))]
    raw = tc.parse(
        _reply(
            _patch(0, 3, "cloud", "Claude"),  # start is 4
            _patch(0, 4, "cloud", "Cloude"),  # not a candidate
            _patch(0, 4, "cloud", "张伟"),  # a made-up name
            _patch(0, 4, "clou", "Claude"),  # not the place sent
            _patch(1, 0, "供电", "Claude"),  # a line with no place
            _patch(True, 4, "cloud", "Claude"),  # a bool is not a line number
            _patch(0, 4, "cloud", "cloud"),
            _patch(0, 2**70, "cloud", "Claude"),
        )
    )
    assert tc.valid(raw, lines, spots) == []


def test_only_high_and_confirmed_are_applied():
    lines = ["我们用 cloud 写了就和平台。", "花了 taken。"]
    spots = [
        tc.Spot(0, 4, "cloud", ("Claude",)),
        tc.Spot(0, 12, "就和平台", ("聚合平台",)),
        tc.Spot(1, 3, "taken", ("Token",)),
    ]
    raw = tc.parse(
        _reply(
            _patch(0, 4, "cloud", "Claude"),
            _patch(0, 12, "就和平台", "聚合平台"),
            _patch(1, 3, "taken", "Token", "low"),
        )
    )
    outcome = tc.settle(lines, tc.valid(raw, lines, spots), CONFIRMED)
    assert outcome.lines == ["我们用 Claude 写了就和平台。", "花了 taken。"]
    assert outcome.applied == [tc.Patch(0, 4, "cloud", "Claude", "high")]
    # Starts are in the changed line: 就和平台 moved by one.
    assert outcome.suggestions == [
        tc.Patch(0, 13, "就和平台", "聚合平台", "high"),
        tc.Patch(1, 3, "taken", "Token", "low"),
    ]


def test_unreadable_replies():
    for bad in ("我改成了 Claude。", '{"changes": []}', '{"patches": "Claude"}', "{", '{"patches": [], "x": NaN}'):
        assert tc.parse(bad) is None, bad
    assert tc.parse('<think>{"patches": [1]}</think>{"patches": []}') == []
    assert tc.parse('{"patches": [7, {"line": true, "start": 1.5, "original": 3}]}') == [tc.RawPatch(), tc.RawPatch()]


def test_integers_and_duplicate_keys_read_as_the_app_does():
    def start(value: str):
        return tc.parse(f'{{"patches": [{{"line": 0, "start": {value}, "original": "a"}}]}}')[0].start

    assert start("0") == 0 and start("-0") == 0 and start(str(2**63 - 1)) == 2**63 - 1
    for not_an_integer in ("0.0", "1e0", "1E2", str(2**63), "9" * 5000):
        assert start(not_an_integer) is None, not_an_integer
    for duplicate in (
        '{"patches": [{"line": 0, "line": 1, "start": 0, "original": "a"}]}',
        '{"patches": [], "patches": [{"line": 0}]}',
    ):
        assert tc.parse(duplicate) is None
    # Keys compare as written, as in the app.
    assert tc.parse('{"patches": [], "K": 1, "\u212a": 2}') == []
    for bad in ('{"patches": [{"original": "\\ud83d"}]}', '{"patches": [], "x": ' + "[" * 64 + "]" * 64 + "}"):
        assert tc.parse(bad) is None, bad


def test_equivalent_spellings_at_one_place_are_both_dropped():
    kelvin = "\u212ailo"  # canonically equal to Kilo in Swift
    lines = ["kilo 来了"]
    spots = [tc.Spot(0, 0, "kilo", ("Kilo", kelvin))]
    raw = tc.parse(_reply(_patch(0, 0, "kilo", "Kilo"), _patch(0, 0, "kilo", kelvin)))
    assert tc.valid(raw, lines, spots) == []


def test_settle_skips_patches_it_cannot_place():
    patches = [
        tc.Patch(0, 0, "kilo", "Kilo", "high"),
        tc.Patch(0, 2, "lo 来", "x", "high"),
        tc.Patch(0, 6, "了了", "y", "high"),
    ]
    outcome = tc.settle(["kilo 来了"], patches, {"Kilo", "x", "y"})
    assert outcome.lines == ["Kilo 来了"]
    assert outcome.applied == [patches[0]] and outcome.suggestions == []


def test_overlaps_are_dropped_and_copies_merge():
    lines = ["找章静谈"]
    spots = [tc.Spot(0, 1, "章静", ("章经", "张静")), tc.Spot(0, 1, "章静谈", ("章经谈",))]
    raw = tc.parse(_reply(_patch(0, 1, "章静", "章经"), _patch(0, 1, "章静谈", "章经谈")))
    assert tc.valid(raw, lines, spots) == []
    copies = tc.parse(_reply(_patch(0, 1, "章静", "章经"), _patch(0, 1, "章静", "章经", "low")))
    assert tc.valid(copies, lines, spots) == [tc.Patch(0, 1, "章静", "章经", "low")]
    unknown = tc.parse(_reply(_patch(0, 1, "章静", "章经", "certain")))
    assert tc.valid(unknown, lines, spots)[0].confidence == "low"


def test_originals_compare_as_written():
    lines = ["café 里"]
    spots = [tc.Spot(0, 0, "café", ("Café",))]
    assert tc.valid(tc.parse(_reply(_patch(0, 0, "café", "Café"))), lines, spots) == []
    assert len(tc.valid(tc.parse(_reply(_patch(0, 0, "café", "Café"))), lines, spots)) == 1


def test_prompt_keeps_the_rules():
    for rule in ("suggested 只能从这个位置的 candidates 里原样选一个", "不新造名字或词", "原样照抄", '{"patches": []}'):
        assert rule in tc.SYSTEM_PROMPT
