"""术语与人名的 AI 裁决 (X23, ADR-015 items 3 and 8), the way the app does it with the user's own
service (ADR-009: one source of prompts). A line-for-line port of
app/ReviveKit/Sources/Assistant/TermCorrector.swift, which is the source: the same prompt, the same
user message byte for byte, the same reply rules. tests/test_term_correction.py checks them against
the fixtures the app's PromptFixtureTests checks too (app/ReviveKit/Tests/AssistantTests/Fixtures/
prompts/term-correct-*).

The places to decide (`Spot`) come from offline recall (the app's `Glossary.Recall`, whose Python
twin is client/glossary_recall.py). Wiring this into the account path, with recall on the server,
is a later step (ADR-015 item 9); this module holds the prompt and the patch rules.

Offsets count Unicode scalars (Python's string indices), as the app's do."""

import json
import re
from dataclasses import dataclass, replace

#: Lines of context on each side of a line with a place (TermCorrector.contextLines).
CONTEXT_LINES = 2
#: Lines with places per request (TermCorrector.spotLinesPerRequest).
SPOT_LINES_PER_REQUEST = 30

CONFIDENCES = ("high", "medium", "low")

SYSTEM_PROMPT = (
    "你在核对一段录音文字稿里的专有名词。语音识别常把术语、产品名、人名听成同音或近音的别的字。\n"
    "用户消息分三部分，每行一个 JSON：\n"
    "- 文字稿片段：line 是句号，text 是这一句\n"
    "- 要判断的位置：这一句里从 start 起的文字是 original（start 从 0 数起，一个字或一个字母算 1），"
    "candidates 是它可能的正确写法\n"
    "- 候选词条：canonical 是标准写法；kind 是 person（人名或称呼）或 term（术语、产品、组织）；note 是说明\n"
    "逐个位置按上下文判断 original 是不是 candidates 里的某个词被听错了：\n"
    "- 确实听错了才给补丁，suggested 只能从这个位置的 candidates 里原样选一个\n"
    "- original 本身说得通（是一个正常的词，或者就是另一个人的名字）时不给补丁\n"
    "- line、start、original 原样照抄这个位置的值；不改别的字，不给没有列出的位置补丁，不新造名字或词\n"
    "confidence：high 是上下文足以确定，medium 是很可能但不确定，low 是猜测。\n"
    "只输出一个 JSON 对象，不要任何别的文字："
    '{"patches": [{"line": 4, "start": 5, "original": "原文", "suggested": "候选里的写法", "confidence": "high"}]}\n'
    '没有要改的位置时输出 {"patches": []}。'
)


@dataclass(frozen=True)
class Spot:
    """A place shown to the model: `original` at `start` in line `line`, and the canonical forms
    it may be, in recall's order."""

    line: int
    start: int
    original: str
    candidates: tuple[str, ...]


@dataclass(frozen=True)
class Term:
    canonical: str
    kind: str  # "person" or "term"
    note: str | None = None
    source: str = "manual"  # learned, manual, imported, legacy
    confirmed_count: int = 0

    @property
    def confirmed(self) -> bool:
        """已确认词条 (GlossaryTerm.isConfirmed): confirmed at least once by the user, or put in by
        the user (added by hand, imported). learned and legacy terms came from an automatic step
        and wait for a confirmation."""
        return self.confirmed_count > 0 or self.source in ("manual", "imported")


@dataclass(frozen=True)
class Patch:
    line: int
    start: int
    original: str
    suggested: str
    confidence: str


@dataclass(frozen=True)
class RawPatch:
    """One entry of `patches` as the model wrote it; a field of the wrong type is None."""

    line: int | None = None
    start: int | None = None
    original: str | None = None
    suggested: str | None = None
    confidence: str | None = None


@dataclass
class Outcome:
    """TermCorrection: the lines with the automatic changes made, and the patches with their
    `start` in those lines."""

    lines: list[str]
    applied: list[Patch]
    suggestions: list[Patch]


def batches(spots: list[Spot]) -> list[list[Spot]]:
    """The places (sorted by line, start, length) split into requests of at most
    SPOT_LINES_PER_REQUEST lines with places."""
    out: list[list[Spot]] = []
    line_count = 0
    for spot in spots:
        if not out or not out[-1] or out[-1][-1].line != spot.line:
            if not out or line_count == SPOT_LINES_PER_REQUEST:
                out.append([])
                line_count = 0
            line_count += 1
        out[-1].append(spot)
    return out


def sent_lines(spots: list[Spot], count: int) -> list[int]:
    sent: set[int] = set()
    for spot in spots:
        sent.update(range(max(0, spot.line - CONTEXT_LINES), min(count - 1, spot.line + CONTEXT_LINES) + 1))
    return sorted(sent)


def _string(text: str) -> str:
    return json.dumps(text, ensure_ascii=False)


def user_message(lines: list[str], spots: list[Spot], terms: list[Term]) -> str:
    """The user message for one request (TermCorrector.userMessage)."""
    rows = ["文字稿片段："]
    for index in sent_lines(spots, len(lines)):
        rows.append(f'{{"line": {index}, "text": {_string(lines[index])}}}')
    rows += ["", "要判断的位置："]
    named: list[str] = []
    for spot in spots:
        candidates = ", ".join(_string(c) for c in spot.candidates)
        rows.append(
            f'{{"line": {spot.line}, "start": {spot.start}, "original": {_string(spot.original)}, '
            f'"candidates": [{candidates}]}}'
        )
        named += [c for c in spot.candidates if c not in named]
    rows += ["", "候选词条："]
    for canonical in named:
        term = next((t for t in terms if t.canonical == canonical), None)
        if term is None:
            continue
        row = f'{{"canonical": {_string(term.canonical)}, "kind": "{term.kind}"'
        if term.note:
            row += f', "note": {_string(term.note)}'
        rows.append(row + "}")
    return "\n".join(rows)


def strip_thinking(text: str) -> str:
    """Removes closed <think>…</think> blocks (ChatClient.stripThinking)."""
    while True:
        open_at = text.find("<think>")
        if open_at < 0:
            return text
        close_at = text.find("</think>", open_at + len("<think>"))
        if close_at < 0:
            return text
        text = text[:open_at] + text[close_at + len("</think>") :]


#: Nesting deeper than this makes a reply unreadable (StrictJSON.maxDepth).
MAX_DEPTH = 64

_SURROGATE = re.compile("[\ud800-\udfff]")


class _Unreadable(ValueError):
    pass


def _reject_constant(name: str):
    raise _Unreadable(name)  # NaN and Infinity are not JSON


def _reject_duplicates(pairs: list[tuple[str, object]]) -> dict:
    out: dict = {}
    for key, value in pairs:
        if key in out:
            raise _Unreadable(f"duplicate key {key!r}")
        out[key] = value
    return out


class _OutOfRange:
    """An integer literal outside Int64 (StrictJSON.integer(nil)): not a line or start."""


def _parse_int(literal: str):
    value = int(literal) if len(literal) <= 20 else None
    return value if value is not None and -(2**63) <= value < 2**63 else _OutOfRange()


def _readable(value, depth: int = 1) -> bool:
    """No container nested deeper than MAX_DEPTH and no lone surrogate in a string or key."""
    if isinstance(value, str):
        return _SURROGATE.search(value) is None
    if isinstance(value, dict):
        return depth <= MAX_DEPTH and all(_readable(k) and _readable(v, depth + 1) for k, v in value.items())
    if isinstance(value, list):
        return depth <= MAX_DEPTH and all(_readable(v, depth + 1) for v in value)
    return True


def _int(value) -> int | None:
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def _str(value) -> str | None:
    return value if isinstance(value, str) else None


def parse(reply: str) -> list[RawPatch] | None:
    """The `patches` of a reply (TermCorrector.parse): the JSON object from the first `{` to the
    last `}` after any <think> block. None when there is none, it cannot be read, or it has no
    `patches` array.

    Read by the app's StrictJSON rules: a duplicate key, NaN or Infinity, a lone escaped
    surrogate or nesting deeper than MAX_DEPTH makes the reply unreadable; `line` and `start` are
    integers only as written without a fraction or exponent (`0.0` is not), within Int64.
    term-correct-cases.json holds samples both sides check."""
    text = strip_thinking(reply)
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        return None
    try:
        obj = json.loads(
            text[start : end + 1],
            parse_constant=_reject_constant,
            parse_int=_parse_int,
            object_pairs_hook=_reject_duplicates,
        )
    except (ValueError, RecursionError):
        return None
    if not _readable(obj):
        return None
    if not isinstance(obj, dict) or not isinstance(obj.get("patches"), list):
        return None
    out = []
    for entry in obj["patches"]:
        if not isinstance(entry, dict):
            out.append(RawPatch())
            continue
        out.append(
            RawPatch(
                line=_int(entry.get("line")),
                start=_int(entry.get("start")),
                original=_str(entry.get("original")),
                suggested=_str(entry.get("suggested")),
                confidence=_str(entry.get("confidence")),
            )
        )
    return out


def valid(raw: list[RawPatch], lines: list[str], spots: list[Spot]) -> list[Patch]:
    """The patches that hold (TermCorrector.valid): the place was sent, the text there is still
    `original`, `suggested` is one of its candidates. Copies merge with the lowest confidence;
    overlapping patches in a line are all dropped."""
    kept: list[Patch] = []
    for p in raw:
        if p.line is None or p.start is None or p.original is None or p.suggested is None:
            continue
        if not 0 <= p.line < len(lines) or p.start < 0:
            continue
        spot = next((s for s in spots if s.line == p.line and s.start == p.start and s.original == p.original), None)
        if spot is None:
            continue
        text = lines[p.line]
        if not p.original or p.start > len(text) - len(p.original):
            continue
        if text[p.start : p.start + len(p.original)] != p.original:
            continue
        if not p.suggested or p.suggested == p.original or p.suggested not in spot.candidates:
            continue
        confidence = p.confidence if p.confidence in CONFIDENCES else "low"
        new = Patch(p.line, p.start, p.original, p.suggested, confidence)
        same = next((i for i, k in enumerate(kept) if replace(k, confidence=confidence) == new), None)
        if same is None:
            kept.append(new)
        else:
            lowest = max(kept[same].confidence, confidence, key=CONFIDENCES.index)
            kept[same] = replace(kept[same], confidence=lowest)

    def overlaps(a: Patch, b: Patch) -> bool:
        return a.line == b.line and b.start < a.start + len(a.original) and a.start < b.start + len(b.original)

    # By position in `kept`, as TermCorrector.valid does.
    clear = [p for i, p in enumerate(kept) if not any(j != i and overlaps(o, p) for j, o in enumerate(kept))]
    return sorted(clear, key=lambda p: (p.line, p.start))


def settle(lines: list[str], patches: list[Patch], confirmed: set[str]) -> Outcome:
    """Makes the high-confidence patches to a confirmed term, each at its own `start` only, and
    returns the rest as suggestions (TermCorrector.settle)."""
    out = list(lines)
    applied: list[Patch] = []
    suggestions: list[Patch] = []
    for index, text in enumerate(lines):
        here = sorted((p for p in patches if p.line == index), key=lambda p: p.start)
        if not here:
            continue
        result = ""
        cursor = 0
        for p in here:
            end = p.start + len(p.original)
            if p.start < cursor or end > len(text):
                continue  # valid() leaves no overlaps; skip one that gets through, as the app does
            result += text[cursor : p.start]
            moved = replace(p, start=len(result))
            if p.confidence == "high" and p.suggested in confirmed:
                result += p.suggested
                applied.append(moved)
            else:
                result += p.original
                suggestions.append(moved)
            cursor = end
        out[index] = result + text[cursor:]
    return Outcome(out, applied, suggestions)
