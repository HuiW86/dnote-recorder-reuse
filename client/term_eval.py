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

`synthetic` runs the text-level cases checked into the repository: the `raw` tier is each
case's recognised text, the `recall` tier is the legacy 纠错词库 (every 常听错成 force-replaced,
longest first, as `Correction.apply` does). It is the baseline that X23 has to beat.

Metrics (§8.3):
- False replacement rate, separately for force-replacements and AI auto edits: an edit is
  false when, after it, the text at that place differs from the reference (right-to-wrong and
  wrong-to-wrong both count). Fewer than 50 edits of a kind is 「样本不足」.
- Fabricated private names: a private name where the reference has none or has another name,
  or a reference name the automatic steps changed into something that is no private name.
  Only what the tiers after `raw` brought in counts. Fewer than 30 reference names is 「样本不足」.
- Term recall: of the glossary terms in the reference, how many the tier writes right.

Text is compared strictly: NFKC and runs of white space collapsed, punctuation, symbols and
case kept, so 「C++」 is not 「C」 and 「Token」 is not 「token」. Alignment uses difflib, not a
minimum edit alignment. Changes less than 3 characters apart are one edit, and an edit is judged
as a whole: the whole Latin word it touches, plus the characters next to it that still differ
from the reference, so a half-fixed word counts as false.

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


def strict(text: str) -> str:
    """NFKC with runs of white space collapsed; punctuation, symbols and case are kept."""
    return _SPACES.sub(" ", unicodedata.normalize("NFKC", text)).strip()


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


def parse_glossary_json(data: dict) -> list[Term]:
    """A §5.17 JSON pack: {"format": "wenjian-glossary", "terms": [{term, type, misheardAs}]}."""
    if data.get("format") != "wenjian-glossary":
        raise ValueError("glossary JSON: format is not wenjian-glossary")
    terms: dict[str, Term] = {}
    for n, item in enumerate(data.get("terms", []), 1):
        canonical = strict(str(item.get("term", "")))
        kind = _KINDS.get(str(item.get("type", "")))
        if not canonical or kind is None:
            raise ValueError(f"glossary JSON: term {n} has no term or an unknown type")
        _merge(terms, canonical, kind, [strict(str(a)) for a in item.get("misheardAs", [])])
    return list(terms.values())


def parse_glossary_csv(text: str) -> list[Term]:
    """A §5.17 CSV pack: header 标准词,类型,常听错成,说明; one 常听错成 per row (RFC 4180)."""
    rows = list(csv.reader(io.StringIO(text.lstrip("﻿"))))
    if not rows or [c.strip() for c in rows[0][:3]] != ["标准词", "类型", "常听错成"]:
        raise ValueError("glossary CSV: the header must start with 标准词,类型,常听错成")
    terms: dict[str, Term] = {}
    for n, row in enumerate(rows[1:], 2):
        if not any(cell.strip() for cell in row):
            continue
        cells = row + [""] * (3 - len(row))
        canonical, kind = strict(cells[0]), _KINDS.get(cells[1].strip())
        if not canonical or kind is None:
            raise ValueError(f"glossary CSV: line {n} has no 标准词 or an unknown 类型")
        _merge(terms, canonical, kind, [strict(cells[2])])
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


# MARK: alignment


class Alignment:
    """Maps spans of `a` to the matching spans of `b`."""

    def __init__(self, a: str, b: str):
        self.a, self.b = a, b
        self.opcodes = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
        self._start = [len(b)] * (len(a) + 1)
        self._end = [0] * (len(a) + 1)
        self._end[0] = 0
        self._start[len(a)] = len(b)
        for tag, a0, a1, b0, b1 in self.opcodes:
            for k in range(a1 - a0):
                if tag == "equal":
                    self._start[a0 + k] = b0 + k
                    self._end[a0 + k + 1] = b0 + k + 1
                else:  # replace, or insert into a (a0..a1 has no match in b)
                    self._start[a0 + k] = b0
                    self._end[a0 + k + 1] = b1
        # An empty span sits between characters; keep the end at or after the start.
        for i in range(1, len(a) + 1):
            self._end[i] = max(self._end[i], self._end[i - 1])

    def span(self, start: int, end: int) -> tuple[int, int]:
        if start == end:
            pos = self._end[start] if start else 0
            return pos, pos
        b0, b1 = self._start[start], self._end[end]
        return b0, max(b0, b1)

    def text(self, start: int, end: int) -> str:
        b0, b1 = self.span(start, end)
        return self.b[b0:b1]


def changed_spans(before: str, after: str) -> list[tuple[int, int]]:
    """Spans of `after` that differ from `before`, nearby ones merged. A pure deletion becomes
    the characters on both sides of it, so it can be judged."""
    spans: list[list[int]] = []
    for tag, _a0, _a1, b0, b1 in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes():
        if tag == "equal":
            continue
        if b0 == b1:  # deletion: judge the neighbours
            b0, b1 = max(0, b0 - 1), min(len(after), b1 + 1)
        if spans and b0 - spans[-1][1] <= MERGE_GAP:
            spans[-1][1] = max(spans[-1][1], b1)
        else:
            spans.append([b0, b1])
    return [(s, e) for s, e in spans]


def occurrences(text: str, names: list[str]) -> list[tuple[int, int, str]]:
    """Non-overlapping occurrences of `names`, longest name first."""
    taken: list[tuple[int, int, str]] = []
    for name in sorted(set(names), key=len, reverse=True):
        start = text.find(name)
        while start != -1:
            end = start + len(name)
            if all(end <= s or start >= e for s, e, _ in taken):
                taken.append((start, end, name))
            start = text.find(name, start + 1)
    return sorted(taken)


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
    fabricated: int = 0
    #: A few examples per kind, for checking the numbers by hand. Contain text: keep local.
    examples: dict[str, list[str]] = field(default_factory=dict)

    @property
    def term_recall(self) -> float | None:
        return self.terms_right / self.terms_in_reference if self.terms_in_reference else None

    def fabrication_verdict(self) -> str:
        if self.names_in_reference < MIN_NAMES:
            return INSUFFICIENT
        return PASS if self.fabricated == 0 else FAIL

    def _example(self, kind: str, text: str) -> None:
        bucket = self.examples.setdefault(kind, [])
        if len(bucket) < 5:
            bucket.append(text)


def _word_char(ch: str) -> bool:
    return ch.isascii() and (ch.isalnum() or ch in "+#._-'")


def widen(text: str, start: int, end: int, mismatched: set[int]) -> tuple[int, int]:
    """An edit is judged as a whole: widened to the whole Latin word it touches, and to the
    neighbouring characters that still differ from the reference (a half-fixed word is wrong)."""
    while True:
        old = (start, end)
        while start > 0 and (start - 1 in mismatched or (_word_char(text[start - 1]) and start < len(text)
                                                         and _word_char(text[start]))):
            start -= 1
        while end < len(text) and (end in mismatched or (end > 0 and _word_char(text[end - 1])
                                                          and _word_char(text[end]))):
            end += 1
        if (start, end) == old:
            return start, end


def judge_edits(reference: str, before: str, after: str, result: TierResult, kind: str) -> Edits:
    """Each change from `before` to `after` is one edit; false when `after` differs from the
    reference there."""
    counts = Edits()
    to_ref = Alignment(after, reference)
    mismatched = {i for tag, a0, a1, _b0, _b1 in to_ref.opcodes if tag != "equal" for i in range(a0, a1)}
    seen: set[tuple[int, int]] = set()
    for start, end in changed_spans(before, after):
        start, end = widen(after, start, end, mismatched)
        if (start, end) in seen:
            continue  # two changes inside one word are one edit
        seen.add((start, end))
        counts.edits += 1
        written, wanted = after[start:end], to_ref.text(start, end)
        if written != wanted:
            counts.false += 1
            result._example(f"{kind}_false", f"{written!r} 应为 {wanted!r}")
    return counts


def count_fabricated(reference: str, raw: str, output: str, names: list[str], result: TierResult) -> int:
    """Private names the steps after `raw` brought in (§8.3)."""
    found = 0
    out_to_ref, out_to_raw = Alignment(output, reference), Alignment(output, raw)
    for start, end, name in occurrences(output, names):
        if out_to_ref.text(start, end) == name:
            continue
        if out_to_raw.text(start, end) == name:
            continue  # already in the recognised text: an ASR error, not a fabrication
        found += 1
        result._example("fabricated", f"写成 {name!r}，参考是 {out_to_ref.text(start, end)!r}")
    ref_to_out, ref_to_raw = Alignment(reference, output), Alignment(reference, raw)
    name_set = set(names)
    for start, end, name in occurrences(reference, names):
        written = ref_to_out.text(start, end)
        if written == name or written in name_set:
            continue  # right, or another name (counted above)
        if written == ref_to_raw.text(start, end):
            continue  # left as recognised
        found += 1
        result._example("fabricated", f"{name!r} 被改成 {written!r}")
    return found


def score_texts(reference: str, tiers: list[tuple[str, str]], terms: list[Term], names: list[str],
                results: dict[str, TierResult]) -> None:
    """Adds one reference and its tier outputs to `results` (keyed by tier)."""
    reference = strict(reference)
    canonicals = [t.canonical for t in terms]
    raw = strict(tiers[0][1])
    previous = raw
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
            result.forced += judge_edits(reference, previous, output, result, "forced")
        elif tier == "ai":
            result.ai = result.ai or Edits()
            result.ai += judge_edits(reference, previous, output, result, "ai")
        result.names_in_reference += len(occurrences(reference, names))
        if tier != "raw":
            result.fabricated += count_fabricated(reference, raw, output, names, result)
        previous = output


def private_names(terms: list[Term], extra: list[str]) -> list[str]:
    return sorted({t.canonical for t in terms if t.kind == "person"} | set(extra))


def verdict(results: dict[str, TierResult], tier: str) -> str:
    """The §8.4 gate of one tier: none for raw and hotword; recall: force-replace rate and no
    fabrication; ai: both rates and no fabrication."""
    if tier not in ("recall", "ai"):
        return NO_GATE
    parts = [results["recall"].forced.verdict() if "recall" in results and results["recall"].forced else INSUFFICIENT,
             results[tier].fabrication_verdict()]
    if tier == "ai":
        parts.append(results["ai"].ai.verdict() if results["ai"].ai else INSUFFICIENT)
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


def _strings(value) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, dict):
        return [s for v in value.values() for s in _strings(v)]
    if isinstance(value, list):
        return [s for v in value for s in _strings(v)]
    return []


def summary_text(path: Path) -> str:
    raw = path.read_text(encoding="utf-8")
    if path.suffix.lower() == ".json":
        return "\n".join(_strings(json.loads(raw)))
    return raw


def summary_fabrications(reference: str, summary: str, names: list[str]) -> list[str]:
    """Private names in a summary that the reference transcript does not have (§8.3)."""
    reference = strict(reference)
    return [name for _s, _e, name in occurrences(strict(summary), names) if name not in reference]


# MARK: reports


def _pct(value: float | None) -> str:
    return "—" if value is None else f"{value * 100:.2f}%"


def _edits(e: Edits | None) -> str:
    return "—" if e is None else f"{e.edits} / {e.false} / {_pct(e.rate)}"


def markdown(results: dict[str, TierResult], summary_fabricated: int | None = None) -> str:
    header = ["档", "条数", "字错率", "术语召回", "强制替换 改动/误替换/率", "AI 自动改 改动/误替换/率",
              "参考里的私有名称", "编造", "判定"]
    rows = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    for tier in TIER_ORDER:
        if tier not in results:
            continue
        r = results[tier]
        cells = [tier, r.files, _pct(r.cer.cer), f"{r.terms_right}/{r.terms_in_reference} {_pct(r.term_recall)}",
                 _edits(r.forced), _edits(r.ai), r.names_in_reference,
                 "—" if tier == "raw" else r.fabricated, verdict(results, tier)]
        rows.append("| " + " | ".join(str(c) for c in cells) + " |")
    if summary_fabricated is not None:
        rows.append("")
        rows.append(f"纪要里的编造：{summary_fabricated}")
    return "\n".join(rows)


def as_json(results: dict[str, TierResult], summary_fabricated: int | None = None,
            with_examples: bool = False) -> str:
    out = []
    for tier in TIER_ORDER:
        if tier not in results:
            continue
        r = results[tier]
        item = {"tier": tier, "files": r.files, "cer": r.cer.cer, "terms_in_reference": r.terms_in_reference,
                "terms_right": r.terms_right, "term_recall": r.term_recall,
                "forced": None if r.forced is None else {**asdict(r.forced), "rate": r.forced.rate},
                "ai": None if r.ai is None else {**asdict(r.ai), "rate": r.ai.rate},
                "names_in_reference": r.names_in_reference,
                "fabricated": None if tier == "raw" else r.fabricated, "verdict": verdict(results, tier)}
        if with_examples:
            item["examples"] = r.examples
        out.append(item)
    return json.dumps({"tiers": out, "summary_fabricated": summary_fabricated}, ensure_ascii=False, indent=2)


def _gate_code(results: dict[str, TierResult]) -> int:
    last = [t for t in TIER_ORDER if t in results][-1]
    return 0 if verdict(results, last) in (PASS, NO_GATE) else 1


# MARK: synthetic cases


CASE_KINDS = ("positive", "counter", "name")


def load_cases(path: Path) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("format") != "wenjian-term-cases":
        raise ValueError("cases: format is not wenjian-term-cases")
    ids = set()
    for case in data.get("cases", []):
        if case.get("kind") not in CASE_KINDS or not case.get("ref") or not case.get("asr"):
            raise ValueError(f"cases: {case.get('id')!r} needs kind ({'/'.join(CASE_KINDS)}), asr and ref")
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
    score.add_argument("--summaries", type=Path, help="summaries (.md, .txt or .json), same file names")
    synthetic = sub.add_parser("synthetic", help="score the checked-in text cases against the legacy baseline")
    synthetic.add_argument("cases", type=Path)
    for p in (score, synthetic):
        p.add_argument("--json", action="store_true")
        p.add_argument("--examples", action="store_true", help="with --json: a few examples (contain text; keep local)")
        p.add_argument("--gate", action="store_true", help="exit 1 unless the last tier passes its gate")
    args = parser.parse_args(argv)

    summary_fabricated = None
    try:
        if args.command == "synthetic":
            results = score_synthetic(load_cases(args.cases))
        else:
            check_tiers([t for t, _ in args.tier])
            terms = load_glossary(args.glossary)
            names = private_names(terms, load_names(args.names) if args.names else [])
            results: dict[str, TierResult] = {}
            files = _read_tier_dirs(args.references, args.tier)
            for _name, reference, texts in files:
                score_texts(reference, texts, terms, names, results)
            if args.summaries:
                summaries = asr_eval._files(args.summaries) | {
                    p.stem: p for p in sorted(args.summaries.glob("*.json"))}
                summary_fabricated = sum(
                    len(summary_fabrications(reference, summary_text(summaries[name]), names))
                    for name, reference, _ in files if name in summaries)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"term_eval: {error}", file=sys.stderr)
        return 2
    print(as_json(results, summary_fabricated, args.examples) if args.json else markdown(results, summary_fabricated))
    return _gate_code(results) if args.gate else 0


if __name__ == "__main__":
    sys.exit(main())
