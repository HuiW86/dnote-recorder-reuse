"""Writes the summary and term-correction prompts as fixtures both the app and the backend test
against (ADR-009: one source of prompts). The app's Summarizer.swift and TermCorrector.swift are the
source: change them, port the change to revive_api/summaries.py or term_correction.py, run this, and
commit the fixtures with both. The app's PromptFixtureTests and the backend's tests/test_summaries.py
and tests/test_term_correction.py then check their own prompts against these files.

term-correct-cases.json also holds whole adjudications: places, terms and model replies in, the
messages sent and the outcome (lines, applied changes, suggestions) out, as the backend computes
them. The app's TermCorrectorTests must come out the same.

    cd backend && .venv/bin/python scripts/make_prompt_fixtures.py
"""

import json
from dataclasses import asdict
from pathlib import Path

from revive_api import summaries as s
from revive_api import term_correction as tc

FIXTURES = Path(__file__).resolve().parents[2] / "app/ReviveKit/Tests/AssistantTests/Fixtures/prompts"


def _spot(line: int, start: int, original: str, *candidates: str) -> tc.Spot:
    return tc.Spot(line, start, original, tuple(candidates))


def _patch(line: int, start: int, original: str, suggested: str, confidence: object = "high") -> dict:
    return {"line": line, "start": start, "original": original, "suggested": suggested, "confidence": confidence}


def _reply(*patches: dict) -> str:
    return json.dumps({"patches": list(patches)}, ensure_ascii=False)


TERMS = [
    tc.Term("领英", "term", "职场社交平台", source="manual"),
    tc.Term("Claude", "term", "AI 模型", source="imported"),
    tc.Term("聚合平台", "term", None, source="learned"),
    tc.Term("沉没成本", "term", "", source="learned", confirmed_count=1),
    tc.Term("章经", "person", "设计组同事", source="legacy"),
    tc.Term("张静", "person", None, source="learned"),
]

# Escapes the user message must write as Python's json.dumps(ensure_ascii=False) does.
ESCAPE_LINES = ['他说"cloud"\\很好\t用', "第二行\n换行\u0001和 \u00e9 e\u0301 😀", "跟 cloud 聊聊"]

CORRECTION_CASES = [
    {
        # ADR-015 item 8, T-M2-56: two 李斌 in one line, only the first misheard: only that one changes.
        "name": "same word twice in a line",
        "lines": ["今天先过一下进度。", "李斌说要找李斌对一下。", "好的。"],
        "spots": [_spot(1, 0, "李斌", "领英"), _spot(1, 5, "李斌", "领英")],
        "replies": [_reply(_patch(1, 0, "李斌", "领英"))],
    },
    {
        "name": "every rule",
        "lines": [
            "开场。",
            "我们用 cloud 写了就和平台的方案。",
            "这是沉默的投入，章静负责。",
            "跟张经确认。",
            *["无关的一句。"] * 6,
            "最后 cloud 一下。",
        ],
        "spots": [
            _spot(1, 4, "cloud", "Claude"),
            _spot(1, 12, "就和平台", "聚合平台"),
            _spot(2, 2, "沉默的投入", "沉没成本"),
            _spot(2, 8, "章静", "章经", "张静"),
            _spot(3, 1, "张经", "章经"),
            _spot(10, 3, "cloud", "Claude"),
        ],
        "replies": [
            "<think>先想想 {不是答案}</think>"
            + _reply(
                # Applied: high and imported (confirmed); 5 -> 6 scalars moves the suggestion after it.
                _patch(1, 4, "cloud", "Claude"),
                # Suggestion: high but learned and never confirmed.
                _patch(1, 12, "就和平台", "聚合平台"),
                # Applied: learned but confirmed once.
                _patch(2, 2, "沉默的投入", "沉没成本"),
                # Two answers for one place: both dropped.
                _patch(2, 8, "章静", "章经"),
                _patch(2, 8, "章静", "张静", "low"),
                # Copies merge with the lowest confidence: a suggestion.
                _patch(3, 1, "张经", "章经"),
                _patch(3, 1, "张经", "章经", "medium"),
                # Dropped: a name nobody put in the glossary, a start that does not hold the
                # original, a line that was not sent, a context line that has no place, wrong types.
                _patch(10, 3, "cloud", "Cloud"),
                _patch(10, 4, "cloud", "Claude"),
                _patch(7, 0, "无关", "Claude"),
                _patch(4, 0, "无关", "Claude"),
                _patch("10", 3, "cloud", "Claude"),
                _patch(10, 3, "cloud", "cloud"),
                {"line": 10, "start": 3, "original": "cloud"},
                "不是对象",
                # Kept with an unknown confidence, as low: a suggestion.
                _patch(10, 3, "cloud", "Claude", "certain"),
            )
        ],
    },
    {
        "name": "an unreadable reply changes nothing",
        "lines": ["我们用 cloud 写。"],
        "spots": [_spot(0, 4, "cloud", "Claude")],
        "replies": ["好的，我改成了 Claude。"],
    },
    {
        "name": "a reply without patches changes nothing",
        "lines": ["我们用 cloud 写。"],
        "spots": [_spot(0, 4, "cloud", "Claude")],
        "replies": ['{"changes": [{"line": 0}]}'],
    },
    {
        # More lines with places than one request takes: the second batch's reply is unreadable.
        "name": "two requests",
        "lines": [f"第{i}句 cloud" for i in range(tc.SPOT_LINES_PER_REQUEST + 2)],
        "spots": [_spot(i, len(f"第{i}句 "), "cloud", "Claude") for i in range(tc.SPOT_LINES_PER_REQUEST + 2)],
        "replies": [_reply(_patch(0, 4, "cloud", "Claude"), _patch(31, 5, "cloud", "Claude")), "{"],
    },
]


def _patches(patches: list[tc.Patch]) -> list[dict]:
    return [asdict(p) for p in patches]


def correction_cases() -> str:
    """Each case run through term_correction, one reply per batch."""
    cases = []
    for case in CORRECTION_CASES:
        lines, spots = case["lines"], case["spots"]
        groups = tc.batches(spots)
        assert len(groups) == len(case["replies"]), case["name"]
        patches: list[tc.Patch] = []
        unread = 0
        for group, reply in zip(groups, case["replies"], strict=True):
            raw = tc.parse(reply)
            if raw is None:
                unread += 1
            else:
                patches += tc.valid(raw, lines, group)
        outcome = tc.settle(lines, patches, {t.canonical for t in TERMS if t.confirmed})
        cases.append(
            {
                "name": case["name"],
                "lines": lines,
                "spots": [{**asdict(s), "candidates": list(s.candidates)} for s in spots],
                "replies": case["replies"],
                "messages": [tc.user_message(lines, group, TERMS) for group in groups],
                "result": {
                    "lines": outcome.lines,
                    "applied": _patches(outcome.applied),
                    "suggestions": _patches(outcome.suggestions),
                    "unreadReplies": unread,
                },
            }
        )
    terms = [
        {
            "canonical": t.canonical,
            "kind": t.kind,
            "note": t.note,
            "source": t.source,
            "confirmedCount": t.confirmed_count,
        }
        for t in TERMS
    ]
    return json.dumps({"terms": terms, "cases": cases}, ensure_ascii=False, indent=2) + "\n"


# name -> text. Keep the same names in PromptFixtureTests.swift and TermCorrectorTests.swift.
CASES = {
    "system-auto.txt": s.system_prompt(None),
    "system-meeting.txt": s.system_prompt("meeting"),
    "system-auto-profession.txt": s.system_prompt(None, " 律师 "),
    "system-concise.txt": s.system_prompt(None, depth="concise"),
    "system-detailed.txt": s.system_prompt(None, depth="detailed"),
    "system-meeting-detailed-profession.txt": s.system_prompt("meeting", "产品经理", "detailed"),
    "chunk-2.txt": s.chunk_prompt(2),
    "chunk-notes.txt": s.chunk_notes(["第一段的要点", "第二段的要点"]),
    "user-65min.txt": s.user_message("第一句。\n第二句。", 3_900_000),
    "retitle.txt": s.RETITLE_PROMPT,
    "retitle-user.txt": s.retitle_message("周会\n下周三上线。", "2026-11-20 09:30"),
    "term-correct-system.txt": tc.SYSTEM_PROMPT,
    "term-correct-user.txt": tc.user_message(
        ESCAPE_LINES, [_spot(0, 3, "cloud", "Claude"), _spot(2, 2, "cloud", "Claude", "领英")], TERMS
    ),
    "term-correct-cases.json": correction_cases(),
}


def main() -> None:
    FIXTURES.mkdir(parents=True, exist_ok=True)
    for name, text in CASES.items():
        (FIXTURES / name).write_text(text, encoding="utf-8", newline="")
    print(f"wrote {len(CASES)} fixtures to {FIXTURES}")


if __name__ == "__main__":
    main()
