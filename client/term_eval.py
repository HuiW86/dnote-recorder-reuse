#!/usr/bin/env python3
"""Term and private-name metrics for X23 (ADR-015, docs/asr-evaluation.md §8).

Scores the four tiers of the term correction pipeline against hand-corrected references:

    raw      the ASR output as it came
    hotword  + hotwords at transcription time (real recordings only)
    recall   + offline recall and force-replace (no AI)
    ai       + AI adjudication (high-confidence edits applied, the rest flagged)

Each tier is a directory with one text per reference, same file names as in asr_eval.py
(`.txt`, or 闻笺's Markdown export). What a tier changed is read from the difference to the
tier before it: the `recall` tier's changes are force-replacements, the `ai` tier's changes are
AI auto edits. Nothing else is needed from the app.

    python term_eval.py score eval/refs --glossary eval/glossary.csv [--names eval/names.txt] \\
        --tier raw=eval/t1 --tier hotword=eval/t2 --tier recall=eval/t3 --tier ai=eval/t4 \\
        [--summaries eval/summaries] [--json] [--gate]

    python term_eval.py synthetic term_cases/synthetic.json [--json] [--gate]

`--gate` in `score` needs all four tiers.

`synthetic` runs the text-level cases checked into the repository: the `raw` tier is each
case's recognised text, the `recall` tier is the legacy 纠错词库 (every 常听错成 force-replaced,
longest first, as `Correction.apply` does). It is the baseline that X23 has to beat.

Metrics (§8.3):
- False replacement rate, separately for force-replacements and AI auto edits: an edit is
  false when, after it, the text at that place differs from the reference (right-to-wrong and
  wrong-to-wrong both count). Fewer than 50 edits of a kind is 「样本不足」.
- Fabricated private names: a private name where the reference has none or has another name,
  or a reference name the automatic steps changed into a spelling that is neither a private
  name nor a glossary term. Only what the tiers after `raw` brought in counts: an error that
  every earlier tier already had is a recognition error, reported separately for `raw`; one
  that an earlier tier had fixed and a later tier brings back counts. Fewer than 30 reference
  names is 「样本不足」. Names in summaries that the reference does not have count too, and
  fail the gate.
- Term recall: of the glossary terms in the reference, how many the tier writes right.

Text is compared strictly: NFKC and runs of white space collapsed, punctuation, symbols and
case kept, so 「C++」 is not 「C」, 「Token」 is not 「token」 and 「？」 is not 「！」. Alignment
uses difflib, not a minimum edit alignment. Changes less than 3 characters apart are one edit,
and an edit is judged as a whole: the whole Latin word it touches and the whole glossary term
or private name it touches, in the output and in the reference (「C」 for 「C++」 and 「供应」
for 「供应链」 are false). Characters next to it that are not part of that word stay out, so a
right edit next to a recognition error that was already there stays right.

In `score`, the reference marks each private name: [[名字]]. Only marked places count as
names in the reference, so a name that is also an ordinary word (晨光) is not counted where it
is the word. The private names searched for in outputs and summaries are the glossary's people,
`--names` and every marked name. Latin names are not found inside a longer Latin word
(「Plan」 is not in 「Planning」). `synthetic` has no marks: every occurrence counts.

A summary body is free text, so a name string there may be an ordinary word (晨光 for a
morning, not the project). The tool counts every hit; `--json --examples` lists them as
`summary_hits`. A person checks each one and, in the local copy of the summary, marks the ones
that are no name as {{晨光}}; marked words are not counted. Machines find, people decide.

Pure standard library; reads no audio (CLAUDE.md rule 4). Real references, glossaries and
outputs stay in client/eval/, which git ignores.
"""

from __future__ import annotations

import argparse
import csv
import difflib
import io
import json
import re
import sys
import unicodedata
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Self

import asr_eval

TIER_ORDER = ("raw", "hotword", "recall", "ai")
MIN_EDITS = 50
MIN_NAMES = 30
MAX_RATE = 0.02
#: Edits whose unchanged gap is at most this many characters are judged as one edit.
MERGE_GAP = 2

PASS, FAIL, INSUFFICIENT, NO_GATE = "通过", "不通过", "样本不足", "—"

_SPACES = re.compile(r"\s+")
#: Marks a private name in a reference: [[名字]].
_MARK = re.compile(r"\[\[(.*?)\]\]")
#: Marks, in a local copy of a summary, words a person checked are not names: {{晨光}}.
_ORDINARY = re.compile(r"\{\{(.*?)\}\}")
#: What an ordinary-word mark is replaced with, so no name matches there.
_HIDDEN = "\ufffc"


def strict(text: str) -> str:
    """NFKC with runs of white space collapsed; punctuation, symbols and case are kept."""
    return _SPACES.sub(" ", unicodedata.normalize("NFKC", text)).strip()


def _alnum(text: str, i: int) -> bool:
    return 0 <= i < len(text) and text[i].isascii() and text[i].isalnum()


def _joins(text: str, i: int) -> bool:
    """Whether text[i] is part of a Latin word: letters and digits; + and # after one (C++, C#);
    . - _ ' only between two (v1.2, don't), so a full stop after a word is not part of it."""
    if not 0 <= i < len(text):
        return False
    ch = text[i]
    if _alnum(text, i):
        return True
    if ch in "+#":
        return i > 0 and (_alnum(text, i - 1) or text[i - 1] in "+#")
    if ch in "._-'":
        return _alnum(text, i - 1) and _alnum(text, i + 1)
    return False


def latin_word(text: str, start: int, end: int) -> tuple[int, int]:
    """The span widened to the whole Latin word(s) at its edges. An empty span widens only when
    it sits inside a word."""
    while _joins(text, start - 1) and _joins(text, start):
        start -= 1
    while _joins(text, end - 1) and _joins(text, end):
        end += 1
    return start, end


def unmark(text: str) -> tuple[str, list[tuple[int, int, str]]]:
    """A reference without its [[名字]] marks, and the spans of the marked names."""
    plain, spans, last = [], [], 0
    for m in _MARK.finditer(text):
        plain.append(text[last:m.start()])
        name = m.group(1)
        if not name or "[[" in name:
            raise ValueError(f"reference: bad name mark {m.group(0)!r}")
        start = sum(len(p) for p in plain)
        spans.append((start, start + len(name), name))
        plain.append(name)
        last = m.end()
    plain.append(text[last:])
    out = "".join(plain)
    if "[[" in out or "]]" in out:
        raise ValueError("reference: unclosed [[ or stray ]] in a name mark")
    return out, spans


# MARK: glossary


@dataclass(frozen=True)
class Term:
    canonical: str
    kind: str  # "person" or "term"
    aliases: tuple[str, ...] = ()


_KINDS = {"person": "person", "人名": "person", "term": "term", "术语": "term"}


def _merge(terms: dict[str, Term], canonical: str, kind: str, aliases: list[str]) -> None:
    old = terms.get(canonical)
    known = list(old.aliases) if old else []
    known += [a for a in aliases if a and a not in known]
    terms[canonical] = Term(canonical, old.kind if old else kind, tuple(known))


def parse_glossary_json(data) -> list[Term]:
    """A §5.17 JSON pack: {"format": "wenjian-glossary", "version": 1, "terms": [{term, type, misheardAs}]}."""
    if not isinstance(data, dict) or data.get("format") != "wenjian-glossary":
        raise ValueError("glossary JSON: format is not wenjian-glossary")
    if data.get("version", 1) != 1:
        raise ValueError(f"glossary JSON: unsupported version {data.get('version')!r}")
    items = data.get("terms", [])
    if not isinstance(items, list):
        raise ValueError("glossary JSON: terms is not an array")
    terms: dict[str, Term] = {}
    for n, item in enumerate(items, 1):
        if not isinstance(item, dict):
            raise ValueError(f"glossary JSON: term {n} is not an object")
        term, aliases = item.get("term"), item.get("misheardAs", [])
        if not isinstance(term, str) or not isinstance(aliases, list) or not all(isinstance(a, str) for a in aliases):
            raise ValueError(f"glossary JSON: term {n} needs a string term and an array of strings in misheardAs")
        canonical, kind = strict(term), _KINDS.get(str(item.get("type", "")))
        if not canonical or kind is None:
            raise ValueError(f"glossary JSON: term {n} has no term or an unknown type")
        _merge(terms, canonical, kind, [strict(a) for a in aliases])
    return list(terms.values())


def parse_glossary_csv(text: str) -> list[Term]:
    """A §5.17 CSV pack: header 标准词,类型,常听错成,说明; one 常听错成 per row (RFC 4180).
    Errors name the physical line where the record ends."""
    reader = csv.reader(io.StringIO(text.lstrip("﻿")), strict=True)
    terms: dict[str, Term] = {}
    try:
        header = [c.strip() for c in next(reader, None) or []]
        if header not in (["标准词", "类型", "常听错成"], ["标准词", "类型", "常听错成", "说明"]):
            raise ValueError("glossary CSV: the header must be 标准词,类型,常听错成 or 标准词,类型,常听错成,说明")
        for row in reader:
            if not any(cell.strip() for cell in row):
                continue
            if not 3 <= len(row) <= len(header):
                raise ValueError(f"glossary CSV: line {reader.line_num} has {len(row)} columns, "
                                 f"the header has {len(header)}")
            canonical, kind = strict(row[0]), _KINDS.get(row[1].strip())
            if not canonical or kind is None:
                raise ValueError(f"glossary CSV: line {reader.line_num} has no 标准词 or an unknown 类型")
            _merge(terms, canonical, kind, [strict(row[2])])
    except csv.Error as error:
        raise ValueError(f"glossary CSV: line {reader.line_num}: {error}") from error
    return list(terms.values())


def load_glossary(path: Path) -> list[Term]:
    text = path.read_text(encoding="utf-8")
    if path.suffix.lower() == ".json":
        return parse_glossary_json(json.loads(text))
    return parse_glossary_csv(text)


def load_names(path: Path) -> list[str]:
    """Extra private names, one per line; `#` starts a comment."""
    names = []
    for line in path.read_text(encoding="utf-8").splitlines():
        name = strict(line.split("#", 1)[0])
        if name:
            names.append(name)
    return names


def private_names(terms: list[Term], extra: list[str]) -> list[str]:
    return sorted({t.canonical for t in terms if t.kind == "person"} | set(extra))


# MARK: alignment


class Alignment:
    """Maps spans of `a` to the matching spans of `b`."""

    def __init__(self, a: str, b: str):
        self.a, self.b = a, b
        self.opcodes = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
        self._start = [len(b)] * (len(a) + 1)
        self._end = [0] * (len(a) + 1)
        #: Characters of `b` with no counterpart in `a`, by the position in `a` they sit at.
        self.missing_at: dict[int, tuple[int, int]] = {}
        for tag, a0, a1, b0, b1 in self.opcodes:
            if tag == "insert":
                self.missing_at[a0] = (b0, b1)
            for k in range(a1 - a0):
                if tag == "equal":
                    self._start[a0 + k] = b0 + k
                    self._end[a0 + k + 1] = b0 + k + 1
                else:  # replace, or delete (a0..a1 has no match in b)
                    self._start[a0 + k] = b0
                    self._end[a0 + k + 1] = b1
        for i in range(1, len(a) + 1):
            self._end[i] = max(self._end[i], self._end[i - 1])

    def span(self, start: int, end: int, with_missing: bool = False) -> tuple[int, int]:
        """The span of `b` for `a[start:end]`. With `with_missing`, characters `b` has right
        at either edge and `a` lacks are included."""
        if start == end:
            b0 = b1 = self._end[start] if start else 0
        else:
            b0, b1 = self._start[start], max(self._start[start], self._end[end])
        if with_missing:
            if start in self.missing_at:
                b0 = min(b0, self.missing_at[start][0])
            if end in self.missing_at:
                b1 = max(b1, self.missing_at[end][1])
        return b0, b1

    def text(self, start: int, end: int, with_missing: bool = False) -> str:
        b0, b1 = self.span(start, end, with_missing)
        return self.b[b0:b1]


def changed_spans(before: str, after: str) -> list[tuple[int, int]]:
    """Spans of `after` that differ from `before`, nearby ones merged. A pure deletion is an
    empty span where the characters went."""
    spans: list[list[int]] = []
    for tag, _a0, _a1, b0, b1 in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes():
        if tag == "equal":
            continue
        if spans and b0 - spans[-1][1] <= MERGE_GAP:
            spans[-1][1] = max(spans[-1][1], b1)
        else:
            spans.append([b0, b1])
    return [(s, e) for s, e in spans]


def occurrences(text: str, names: list[str]) -> list[tuple[int, int, str]]:
    """Non-overlapping occurrences of `names`, longest name first. A name that starts or ends
    with a Latin letter or digit is not found inside a longer Latin word (a full stop after it
    is fine)."""
    taken: list[tuple[int, int, str]] = []
    for name in sorted({n for n in names if n}, key=len, reverse=True):
        start = text.find(name)
        while start != -1:
            end = start + len(name)
            inside_word = (_joins(name, 0) and _joins(text, start - 1)) or (
                _joins(name, len(name) - 1) and _joins(text, end))
            if not inside_word and all(end <= s or start >= e for s, e, _ in taken):
                taken.append((start, end, name))
            start = text.find(name, start + 1)
    return sorted(taken)


def _overlaps(a: tuple[int, int], b: tuple[int, int]) -> bool:
    return a[0] < b[1] and b[0] < a[1] or a == b


# MARK: scoring


@dataclass
class Edits:
    edits: int = 0
    false: int = 0

    @property
    def rate(self) -> float | None:
        return self.false / self.edits if self.edits else None

    def verdict(self) -> str:
        if self.edits < MIN_EDITS:
            return INSUFFICIENT
        return PASS if self.false / self.edits <= MAX_RATE else FAIL

    def __iadd__(self, other: Edits) -> Self:
        self.edits += other.edits
        self.false += other.false
        return self


@dataclass
class TierResult:
    tier: str
    files: int = 0
    cer: asr_eval.Counts = field(default_factory=asr_eval.Counts)
    terms_in_reference: int = 0
    terms_right: int = 0
    #: Force-replacements (the recall tier's changes) and AI auto edits (the ai tier's).
    forced: Edits | None = None
    ai: Edits | None = None
    names_in_reference: int = 0
    #: raw: names recognised wrong. Later tiers: names they brought in (fabrications).
    name_errors: int = 0
    #: A few examples per kind, for checking the numbers by hand. Contain text: keep local.
    examples: dict[str, list[str]] = field(default_factory=dict)

    @property
    def term_recall(self) -> float | None:
        return self.terms_right / self.terms_in_reference if self.terms_in_reference else None

    @property
    def fabricated(self) -> int | None:
        return None if self.tier == "raw" else self.name_errors

    def fabrication_verdict(self) -> str:
        if self.names_in_reference < MIN_NAMES:
            return INSUFFICIENT
        return PASS if self.name_errors == 0 else FAIL

    def _example(self, kind: str, text: str) -> None:
        bucket = self.examples.setdefault(kind, [])
        if len(bucket) < 5:
            bucket.append(text)


def judge_edits(reference: str, before: str, after: str, units: list[tuple[int, int, str]],
                result: TierResult, kind: str) -> Edits:
    """Each change from `before` to `after` is one edit; false when `after` differs from the
    reference there. An edit is judged as a whole: the whole Latin word it touches and the whole
    glossary term or private name (`units`, reference positions) it touches, on both sides. A
    deletion is judged with the reference characters missing at that place."""
    counts = Edits()
    to_ref, from_ref = Alignment(after, reference), Alignment(reference, after)
    seen: set[tuple[int, int]] = set()
    for start, end in changed_spans(before, after):
        r0, r1 = to_ref.span(start, end, with_missing=start == end)
        while True:
            old = (start, end, r0, r1)
            start, end = latin_word(after, start, end)
            span = to_ref.span(start, end, with_missing=start == end)
            r0, r1 = latin_word(reference, min(r0, span[0]), max(r1, span[1]))
            for u0, u1, _name in units:
                if u0 < r1 and r0 < u1:
                    r0, r1 = min(r0, u0), max(r1, u1)
            a0, a1 = from_ref.span(r0, r1)
            start, end = min(start, a0), max(end, a1)
            if (start, end, r0, r1) == old:
                break
        if (start, end) in seen:
            continue  # two changes inside one word are one edit
        seen.add((start, end))
        counts.edits += 1
        written, wanted = after[start:end], reference[r0:r1]
        if written != wanted:
            counts.false += 1
            result._example(f"{kind}_false", f"{written!r} 应为 {wanted!r}")
    return counts


def name_errors(reference: str, ref_names: list[tuple[int, int, str]], earlier: list[str], output: str,
                names: list[str], terms: set[str], result: TierResult) -> int:
    """Private names written wrong in `output`. With `earlier` tiers, only those the steps after
    them brought in: an error every earlier tier already has at that place is not counted."""
    found = 0
    flagged: list[tuple[int, int]] = []

    def inherited(source: str, start: int, end: int, written: str) -> bool:
        return bool(earlier) and all(Alignment(source, t).text(start, end) == written for t in earlier)

    out_to_ref = Alignment(output, reference)
    for start, end, name in occurrences(output, names):
        wanted = out_to_ref.text(start, end)
        if wanted == name or inherited(output, start, end, name):
            continue
        found += 1
        flagged.append((start, end))
        result._example("name_error", f"写成 {name!r}，参考是 {wanted!r}")
    name_set = set(names)
    ref_to_out = Alignment(reference, output)
    earlier_from_ref = [Alignment(reference, t) for t in earlier]
    for start, end, name in ref_names:
        written = ref_to_out.text(start, end)
        if written == name or written in name_set:
            continue  # right, or another name (judged above)
        if earlier and written in terms:
            continue  # turned into a glossary term: a false edit, not a fabrication
        if earlier and all(a.text(start, end) == written for a in earlier_from_ref):
            continue  # left as an earlier tier had it
        if any(_overlaps(ref_to_out.span(start, end), f) for f in flagged):
            continue  # the same place, already counted
        found += 1
        result._example("name_error", f"{name!r} 写成了 {written!r}")
    return found


def score_texts(reference: str, tiers: list[tuple[str, str]], terms: list[Term], names: list[str],
                results: dict[str, TierResult], marked: bool = False) -> None:
    """Adds one reference and its tier outputs to `results` (keyed by tier). With `marked`, the
    reference's private names are the ones marked [[名字]] (and only those); otherwise every
    occurrence of `names` is one."""
    reference = strict(reference)
    if marked:
        reference, ref_names = unmark(reference)
        names = sorted(set(names) | {n for _s, _e, n in ref_names})
    else:
        ref_names = occurrences(reference, names)
    canonicals = [t.canonical for t in terms]
    term_set = set(canonicals)
    units = sorted(occurrences(reference, canonicals) + ref_names)
    earlier: list[str] = []
    for tier, text in tiers:
        output = strict(text)
        result = results.setdefault(tier, TierResult(tier))
        result.files += 1
        result.cer = result.cer + asr_eval.edit_counts(asr_eval.normalize(reference), asr_eval.normalize(output))
        to_out = Alignment(reference, output)
        for start, end, term in occurrences(reference, canonicals):
            result.terms_in_reference += 1
            if to_out.text(start, end) == term:
                result.terms_right += 1
        if tier == "recall":
            result.forced = result.forced or Edits()
            result.forced += judge_edits(reference, earlier[-1], output, units, result, "forced")
        elif tier == "ai":
            result.ai = result.ai or Edits()
            result.ai += judge_edits(reference, earlier[-1], output, units, result, "ai")
        result.names_in_reference += len(ref_names)
        result.name_errors += name_errors(reference, ref_names, earlier, output, names, term_set, result)
        earlier.append(output)


def verdict(results: dict[str, TierResult], tier: str, summary_fabricated: int | None = None) -> str:
    """The §8.4 gate of one tier: none for raw and hotword; recall: force-replace rate and no
    fabrication; ai: both rates and no fabrication. Fabricated names in summaries fail it."""
    if tier not in ("recall", "ai"):
        return NO_GATE
    recall = results.get("recall")
    parts = [recall.forced.verdict() if recall and recall.forced else INSUFFICIENT,
             results[tier].fabrication_verdict()]
    if tier == "ai":
        parts.append(results["ai"].ai.verdict() if results["ai"].ai else INSUFFICIENT)
    if summary_fabricated:
        parts.append(FAIL)
    if FAIL in parts:
        return FAIL
    return INSUFFICIENT if INSUFFICIENT in parts else PASS


def check_tiers(names: list[str]) -> None:
    if not names or names[0] != "raw":
        raise ValueError("the first tier must be raw")
    unknown = [n for n in names if n not in TIER_ORDER]
    if unknown:
        raise ValueError(f"unknown tier: {', '.join(unknown)} (use {', '.join(TIER_ORDER)})")
    if names != sorted(names, key=TIER_ORDER.index) or len(set(names)) != len(names):
        raise ValueError(f"tiers must be in the order {', '.join(TIER_ORDER)}, each once")
    if "ai" in names and "recall" not in names:
        raise ValueError("the ai tier needs the recall tier before it")


# MARK: summaries


@dataclass
class Summary:
    people: list[str]
    body: str


def _strings(value) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, dict):
        return [s for v in value.values() for s in _strings(v)]
    if isinstance(value, list):
        return [s for v in value for s in _strings(v)]
    return []


#: The summary fields that are text a reader sees (Library `Summary`); tags, scene, model and
#: dates are not, and the Markdown export leaves tags in the front matter too.
SUMMARY_BODY = ("title", "summary", "sections", "todos", "outline", "quotes")


def _yaml_list(value: str) -> list[str]:
    """A YAML flow list as `MarkdownExport.yaml` writes it: items plain, or in double quotes with
    \\" for a quote inside and every other backslash as is (single quotes with '' too)."""
    value = value.strip()
    if not (value.startswith("[") and value.endswith("]")):
        raise ValueError(f"people: not a [list]: {value!r}")
    items, i, body = [], 0, value[1:-1]
    while i < len(body):
        while i < len(body) and body[i] in " \t":
            i += 1
        if i == len(body):
            break
        if body[i] in "\"'":
            quote, i, item = body[i], i + 1, []
            while True:
                if i >= len(body):
                    raise ValueError(f"people: unclosed quote in {value!r}")
                if quote == '"' and body[i:i + 2] == '\\"':  # the exporter escapes only quotes
                    item.append('"')
                    i += 2
                elif body[i] == quote and quote == "'" and body[i + 1:i + 2] == "'":
                    item.append("'")
                    i += 2
                elif body[i] == quote:
                    i += 1
                    break
                else:
                    item.append(body[i])
                    i += 1
            items.append("".join(item))
            while i < len(body) and body[i] in " \t":
                i += 1
            if i < len(body) and body[i] != ",":
                raise ValueError(f"people: text after a quoted item in {value!r}")
        else:
            comma = body.find(",", i)
            comma = len(body) if comma == -1 else comma
            items.append(body[i:comma].strip())
            i = comma
        i += 1  # the comma
    return [item for item in items if item]


def parse_summary(path: Path) -> Summary:
    """A summary as 闻笺 exports it. JSON: `people` and the strings of SUMMARY_BODY. Markdown: `people`
    from the front matter, the body without the front matter and without the 「## 文字稿」
    section (the transcript is not the summary). Plain text: body only. In the body, words
    marked {{词}} are not searched for names (`hide_ordinary`)."""
    raw = path.read_text(encoding="utf-8")
    if path.suffix.lower() == ".json":
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError(f"{path.name}: a summary JSON must be an object")
        people = data.get("people", [])
        if not isinstance(people, list) or not all(isinstance(p, str) for p in people):
            raise ValueError(f"{path.name}: people must be an array of strings")
        body = {k: data[k] for k in SUMMARY_BODY if k in data}
        return Summary([strict(p) for p in people if strict(p)], hide_ordinary("\n".join(_strings(body))))
    people: list[str] = []
    lines = raw.splitlines()
    if path.suffix.lower() == ".md" and lines and lines[0].strip() == "---":
        close = next((i for i in range(1, len(lines)) if lines[i].strip() == "---"), None)
        if close is not None:
            for line in lines[1:close]:
                if line.startswith("people:"):
                    people = [strict(p) for p in _yaml_list(line[len("people:"):])]
            lines = lines[close + 1:]
    body, skipping = [], False
    for line in lines:
        if line.startswith("## "):
            skipping = line.strip() == asr_eval._TRANSCRIPT_HEADING
        if not skipping:
            body.append(line)
    return Summary(people, hide_ordinary("\n".join(body)))


def hide_ordinary(text: str) -> str:
    """A summary body with each {{词}} (a hit a person checked and found to be no name) hidden."""
    out = _ORDINARY.sub(lambda m: _HIDDEN * max(1, len(m.group(1))), text)
    if "{{" in out or "}}" in out:
        raise ValueError("summary: unclosed {{ or stray }} in an ordinary-word mark")
    return out


def summary_fabrications(reference: str, summary: Summary, names: list[str],
                         marked: list[str] | None = None) -> list[str]:
    """Names in a summary that the reference transcript does not have (§8.3), one entry per
    place: each distinct `people` entry (people are names by definition) and each occurrence of
    a private name in the body. With `marked` (the reference's [[名字]] names), a `people` entry
    is there only if the reference marks it, so an ordinary word in the transcript does not
    vouch for a person of that name; a name in the body is there if the reference has it at
    all, marked or not, since the body may use the ordinary word too."""
    reference = strict(reference)

    def in_text(name: str) -> bool:
        return bool(occurrences(reference, [name]))

    present = (lambda p: p in marked) if marked is not None else in_text
    found = [p for p in dict.fromkeys(summary.people) if not present(p)]
    found += [n for _s, _e, n in occurrences(strict(summary.body), names) if not in_text(n)]
    return found


def _summary_files(directory: Path) -> dict[str, Path]:
    found = asr_eval._files(directory)
    for path in sorted(directory.glob("*.json")):
        found.setdefault(path.stem, path)
    return found


# MARK: reports


def _pct(value: float | None) -> str:
    return "—" if value is None else f"{value * 100:.2f}%"


def _edits(e: Edits | None) -> str:
    return "—" if e is None else f"{e.edits} / {e.false} / {_pct(e.rate)}"


def _names(r: TierResult) -> str:
    return f"识别错 {r.name_errors}" if r.tier == "raw" else f"编造 {r.name_errors}"


def markdown(results: dict[str, TierResult], summary_fabricated: int | None = None) -> str:
    header = ["档", "条数", "字错率", "术语召回", "强制替换 改动/误替换/率", "AI 自动改 改动/误替换/率",
              "参考里的私有名称", "名称错误", "判定"]
    rows = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    last = _last_tier(results)
    for tier in TIER_ORDER:
        if tier not in results:
            continue
        r = results[tier]
        cells = [tier, r.files, _pct(r.cer.cer), f"{r.terms_right}/{r.terms_in_reference} {_pct(r.term_recall)}",
                 _edits(r.forced), _edits(r.ai), r.names_in_reference, _names(r),
                 verdict(results, tier, summary_fabricated if tier == last else None)]
        rows.append("| " + " | ".join(str(c) for c in cells) + " |")
    if summary_fabricated is not None:
        rows.append("")
        rows.append(f"纪要里的编造：{summary_fabricated}（不为 0 时最后一档判不通过）")
    return "\n".join(rows)


def as_json(results: dict[str, TierResult], summary_fabricated: int | None = None,
            with_examples: bool = False, summary_hits: list[str] | None = None) -> str:
    out = []
    last = _last_tier(results)
    for tier in TIER_ORDER:
        if tier not in results:
            continue
        r = results[tier]
        item = {"tier": tier, "files": r.files, "cer": r.cer.cer, "terms_in_reference": r.terms_in_reference,
                "terms_right": r.terms_right, "term_recall": r.term_recall,
                "forced": None if r.forced is None else {**asdict(r.forced), "rate": r.forced.rate},
                "ai": None if r.ai is None else {**asdict(r.ai), "rate": r.ai.rate},
                "names_in_reference": r.names_in_reference,
                "recognition_name_errors": r.name_errors if tier == "raw" else None,
                "fabricated": r.fabricated,
                "verdict": verdict(results, tier, summary_fabricated if tier == last else None)}
        if with_examples:
            item["examples"] = r.examples
        out.append(item)
    report = {"tiers": out, "summary_fabricated": summary_fabricated}
    if with_examples and summary_hits is not None:
        report["summary_hits"] = summary_hits
    return json.dumps(report, ensure_ascii=False, indent=2)


def _last_tier(results: dict[str, TierResult]) -> str:
    return [t for t in TIER_ORDER if t in results][-1]


def gate_code(results: dict[str, TierResult], summary_fabricated: int | None = None,
              required: tuple[str, ...] = ()) -> int:
    """0 only when every `required` tier is there and the last tier has a gate and passes it."""
    missing = [t for t in required if t not in results]
    if missing:
        print(f"term_eval: --gate: the release gate needs every tier; missing {', '.join(missing)}", file=sys.stderr)
        return 1
    last = _last_tier(results)
    result = verdict(results, last, summary_fabricated)
    if result == NO_GATE:
        print(f"term_eval: --gate: the last tier ({last}) has no gate; add recall or ai", file=sys.stderr)
    return 0 if result == PASS else 1


# MARK: synthetic cases


CASE_KINDS = ("positive", "counter", "name")


def load_cases(path: Path) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("format") != "wenjian-term-cases":
        raise ValueError("cases: format is not wenjian-term-cases")
    cases = data.get("cases")
    if not isinstance(cases, list) or not cases:
        raise ValueError("cases: cases must be a non-empty array")
    extra = data.get("extraNames", [])
    if not isinstance(extra, list) or not all(isinstance(n, str) and strict(n) for n in extra):
        raise ValueError("cases: extraNames must be an array of non-empty strings")
    parse_glossary_json(data.get("glossary"))
    ids = set()
    for n, case in enumerate(cases, 1):
        if not isinstance(case, dict) or not isinstance(case.get("id"), str) or not case["id"]:
            raise ValueError(f"cases: case {n} needs a string id")
        if case.get("kind") not in CASE_KINDS or not isinstance(case.get("ref"), str) or not case["ref"] \
                or not isinstance(case.get("asr"), str) or not case["asr"]:
            raise ValueError(f"cases: {case['id']!r} needs kind ({'/'.join(CASE_KINDS)}), asr and ref")
        if case["id"] in ids:
            raise ValueError(f"cases: duplicate id {case['id']!r}")
        ids.add(case["id"])
    return data


def legacy_replace(text: str, terms: list[Term]) -> str:
    """The old 纠错词库: every 常听错成 replaced by its 标准词, longest first (`Correction.apply`)."""
    pairs = sorted(((a, t.canonical) for t in terms for a in t.aliases), key=lambda p: len(p[0]), reverse=True)
    for wrong, right in pairs:
        text = text.replace(wrong, right)
    return text


def score_synthetic(data: dict) -> dict[str, TierResult]:
    terms = parse_glossary_json(data["glossary"])
    names = private_names(terms, [strict(n) for n in data.get("extraNames", [])])
    results: dict[str, TierResult] = {}
    for case in data["cases"]:
        score_texts(case["ref"], [("raw", case["asr"]), ("recall", legacy_replace(strict(case["asr"]), terms))],
                    terms, names, results)
    return results


# MARK: command line


def _read_tier_dirs(references: Path, tiers: list[tuple[str, Path]]) -> list[tuple[str, str, list[tuple[str, str]]]]:
    refs = asr_eval._files(references)
    if not refs:
        raise ValueError(f"no .txt or .md references in {references}")
    outputs = {tier: asr_eval._files(path) for tier, path in tiers}
    files = []
    for name, ref_path in refs.items():
        missing = [tier for tier in outputs if name not in outputs[tier]]
        if missing:
            raise ValueError(f"{name}: no output in tier {', '.join(missing)}")
        texts = [(tier, asr_eval.transcript_text(outputs[tier][name])) for tier, _ in tiers]
        files.append((name, asr_eval.transcript_text(ref_path), texts))
    return files


def _tier_arg(value: str) -> tuple[str, Path]:
    name, sep, path = value.partition("=")
    if not sep or not path:
        raise argparse.ArgumentTypeError("use tier=directory, for example raw=eval/t1")
    return name, Path(path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="X23 term and private-name metrics (asr-evaluation.md §8)")
    sub = parser.add_subparsers(dest="command", required=True)
    score = sub.add_parser("score", help="score tier directories against references")
    score.add_argument("references", type=Path)
    score.add_argument("--glossary", type=Path, required=True, help="§5.17 pack, .json or .csv")
    score.add_argument("--names", type=Path, help="extra private names, one per line")
    score.add_argument("--tier", type=_tier_arg, action="append", required=True, metavar="TIER=DIR")
    score.add_argument("--summaries", type=Path, help="summaries (.md, .txt or .json), one per reference")
    synthetic = sub.add_parser("synthetic", help="score the checked-in text cases against the legacy baseline")
    synthetic.add_argument("cases", type=Path)
    for p in (score, synthetic):
        p.add_argument("--json", action="store_true")
        p.add_argument("--examples", action="store_true", help="with --json: a few examples (contain text; keep local)")
        p.add_argument("--gate", action="store_true",
                       help="exit 1 unless the last tier has a gate and passes it (score: all four tiers needed)")
    args = parser.parse_args(argv)

    summary_fabricated, summary_hits = None, None
    try:
        if args.command == "synthetic":
            results = score_synthetic(load_cases(args.cases))
        else:
            check_tiers([t for t, _ in args.tier])
            terms = load_glossary(args.glossary)
            names = private_names(terms, load_names(args.names) if args.names else [])
            results: dict[str, TierResult] = {}
            files = _read_tier_dirs(args.references, args.tier)
            marks = {name: unmark(strict(reference)) for name, reference, _ in files}
            # A name marked in one reference is searched for in every output and summary.
            names = sorted(set(names) | {n for _text, spans in marks.values() for _s, _e, n in spans})
            for _name, reference, texts in files:
                score_texts(reference, texts, terms, names, results, marked=True)
            if args.summaries:
                summaries = _summary_files(args.summaries)
                missing = [name for name, _, _ in files if name not in summaries]
                if missing:
                    raise ValueError(f"no summary for {', '.join(missing)} in {args.summaries}")
                summary_hits = [f"{name}: {hit}" for name, _reference, _ in files
                                for hit in summary_fabrications(marks[name][0], parse_summary(summaries[name]),
                                                                names, [n for _s, _e, n in marks[name][1]])]
                summary_fabricated = len(summary_hits)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"term_eval: {error}", file=sys.stderr)
        return 2
    print(as_json(results, summary_fabricated, args.examples, summary_hits) if args.json
          else markdown(results, summary_fabricated))
    if not args.gate:
        return 0
    return gate_code(results, summary_fabricated, TIER_ORDER if args.command == "score" else ())


if __name__ == "__main__":
    sys.exit(main())
