#!/usr/bin/env python3
"""Offline candidate recall for X23 (ADR-015 items 6-7): the Python twin of the Swift
`Glossary.Recall`. Both read the same pinyin table and must give the same candidates for the
same input, character for character; `fixtures` writes the shared samples the Swift tests
compare against (T-M2-54).

Recall only finds candidates: places that may be a glossary term written wrong. It changes no
text. The AI adjudication or a person decides each one in context (ADR-015 items 3 and 8), so
an ordinary word that looks like a misheard form (供电 in 供电局) is a candidate too.

For each term with the ASR hint on, in one line of text, by Unicode scalar offset:

- alias: an exact 常听错成, case kept. A Latin one must not continue a Latin word.
- pinyin: a canonical of 2 or more Han characters; every window of the same length whose
  characters all have readings, is not the canonical (nor another term's), and whose pinyin
  costs at most max(1, n // 2) when n >= 4, else 1. Per character, the cheapest pair of
  readings: 0 same, 1 same after fuzzy normalisation (zh/z, ch/c, sh/s, initial n/l,
  ang/an, eng/en, ing/in), 2 one letter apart, 3 otherwise; the same character costs 0.
- letter case / spelling: a canonical that is one ASCII word; each ASCII word of the line
  that is not it (nor another term's canonical): same letters in another case (cost 1), or,
  for a canonical of 4 or more letters, the same first letter and at most len // 3 letter
  edits (cost 2 per edit).

One candidate per (start, length, term): the cheapest, alias before case before spelling
before pinyin. Sorted by start, then length, then the term's index.

    python glossary_recall.py fixtures          # rewrite the Swift test samples
    python glossary_recall.py fixtures --check  # exit 1 if they are out of date
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import asdict, dataclass
from functools import cache
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TABLE = ROOT / "app" / "ReviveKit" / "Sources" / "Glossary" / "PinyinTable.swift"
FIXTURE = ROOT / "app" / "ReviveKit" / "Tests" / "GlossaryTests" / "Fixtures" / "recall.json"
CASES = Path(__file__).resolve().parent / "term_cases" / "synthetic.json"

REASONS = ("alias", "letterCase", "spelling", "pinyin")
_ROW = re.compile(r'^\s*"([a-z]+) (.+)",$')


@cache
def readings() -> dict[str, frozenset[str]]:
    table: dict[str, set[str]] = {}
    for line in TABLE.read_text(encoding="utf-8").splitlines():
        m = _ROW.match(line)
        if m:
            for ch in m.group(2):
                table.setdefault(ch, set()).add(m.group(1))
    if not table:
        raise ValueError(f"no pinyin rows in {TABLE}")
    return {ch: frozenset(s) for ch, s in table.items()}


def fuzzy(syllable: str) -> str:
    for hard, soft in (("zh", "z"), ("ch", "c"), ("sh", "s")):
        if syllable.startswith(hard):
            syllable = soft + syllable[len(hard):]
            break
    else:
        if syllable.startswith("n") and syllable not in ("n", "ng"):
            syllable = "l" + syllable[1:]
    if syllable.endswith(("ang", "eng", "ing")):
        syllable = syllable[:-1]
    return syllable


def edit_distance(a: str, b: str) -> int:
    row = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        prev, row[0] = row[0], i
        for j, cb in enumerate(b, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (ca != cb))
    return row[-1]


def syllable_cost(a: str, b: str) -> int:
    if a == b:
        return 0
    if fuzzy(a) == fuzzy(b):
        return 1
    return 2 if edit_distance(a, b) == 1 else 3


def char_cost(a: str, b: str) -> int:
    if a == b:
        return 0
    table = readings()
    return min(syllable_cost(x, y) for x in sorted(table[a]) for y in sorted(table[b]))


def pinyin_budget(n: int) -> int:
    return max(1, n // 2) if n >= 4 else 1


def _ascii_alnum(ch: str) -> bool:
    return ch.isascii() and ch.isalnum()


def _ascii_word(text: str) -> bool:
    return bool(text) and all(_ascii_alnum(ch) for ch in text)


@dataclass(frozen=True)
class Term:
    canonical: str
    aliases: tuple[str, ...] = ()
    asr_hint: bool = True


@dataclass(frozen=True)
class Candidate:
    start: int
    length: int
    original: str
    canonical: str
    reason: str
    cost: int


def recall(line: str, terms: list[Term]) -> list[Candidate]:
    table = readings()
    canonicals = {t.canonical for t in terms}
    best: dict[tuple[int, int, int], tuple[int, int, Candidate]] = {}

    def add(index: int, start: int, length: int, term: Term, reason: str, cost: int) -> None:
        key = (start, length, index)
        rank = (cost, REASONS.index(reason))
        if key not in best or rank < best[key][:2]:
            best[key] = (*rank, Candidate(start, length, line[start:start + length], term.canonical, reason, cost))

    words = [(m.start(), m.group()) for m in re.finditer(r"[A-Za-z0-9]+", line)]
    for index, term in enumerate(terms):
        if not term.asr_hint or not term.canonical:
            continue
        canonical = term.canonical
        for alias in dict.fromkeys(term.aliases):
            if not alias or alias == canonical:
                continue
            start = line.find(alias)
            while start != -1:
                end = start + len(alias)
                inside = (_ascii_alnum(alias[0]) and start > 0 and _ascii_alnum(line[start - 1])) or (
                    _ascii_alnum(alias[-1]) and end < len(line) and _ascii_alnum(line[end]))
                if not inside:
                    add(index, start, len(alias), term, "alias", 0)
                start = line.find(alias, start + 1)
        n = len(canonical)
        if n >= 2 and all(ch in table for ch in canonical):
            budget = pinyin_budget(n)
            for start in range(len(line) - n + 1):
                window = line[start:start + n]
                if window in canonicals or not all(ch in table for ch in window):
                    continue
                cost = 0
                for a, b in zip(window, canonical, strict=True):
                    cost += char_cost(a, b)
                    if cost > budget:
                        break
                if cost <= budget:
                    add(index, start, n, term, "pinyin", cost)
        if _ascii_word(canonical):
            lower = canonical.lower()
            for start, word in words:
                if word in canonicals:
                    continue
                if word.lower() == lower:
                    add(index, start, len(word), term, "letterCase", 1)
                elif len(canonical) >= 4 and word[0].lower() == lower[0]:
                    edits = edit_distance(word.lower(), lower)
                    if edits <= len(canonical) // 3:
                        add(index, start, len(word), term, "spelling", 2 * edits)
    return [c for _key, (_c, _r, c) in sorted(best.items())]


# MARK: shared samples


#: Lines beyond the synthetic set, for the paths it does not reach.
EXTRA_LINES = [
    "我们用 claude 写代码，CLAUDE 也行。",
    "这批 tokens 按 Tokn 计价。",
    "聚合平太下周上线，具和平台也要改。",
    "陶星叶和陶新也都在。",
    "简一河、剪一禾都写错了。",
    "闻州说的，文舟也同意。",
    "供应连和供硬链的问题。",
    "cloudy 天气，Cloud 和 clouds 不是一回事。",
    "",
    "纯英文 no terms here at all.",
]


def fixture_terms(data: dict) -> list[Term]:
    terms = [Term(t["term"], tuple(t.get("misheardAs", []))) for t in data["glossary"]["terms"]]
    terms.append(Term("不提示", ("不提示的错写",), asr_hint=False))
    return terms


#: Small glossaries for edge cases: text compared as written, never by canonical equivalence.
EDGE_GROUPS = [
    # K and the Kelvin sign U+212A; composed é and e + U+0301.
    ([Term("k"), Term("\u212a"), Term("caf\u00e9", ("cafe",)), Term("cafe\u0301")],
     ["\U0001f600\u212a", "\U0001f600K k", "caf\u00e9 cafe\u0301 cafe", "\u212a\u212a", "Cafe CAFE\u0301"]),
    # Empty aliases and an alias equal to its own term are ignored; duplicate aliases count once.
    ([Term("闻舟", ("", "闻舟", "闻州", "闻州"))], ["闻州和闻舟", "闻"]),
]


def build_fixture() -> str:
    data = json.loads(CASES.read_text(encoding="utf-8"))
    terms = fixture_terms(data)
    lines = list(dict.fromkeys([c["asr"] for c in data["cases"]] + [c["ref"] for c in data["cases"]] + EXTRA_LINES
                               + ["这里有不提示的错写。"]))
    groups = [(terms, lines), *EDGE_GROUPS]
    out = {
        "note": "Generated by client/glossary_recall.py fixtures from client/term_cases/synthetic.json. Do not edit.",
        "groups": [{
            "terms": [{"canonical": t.canonical, "aliases": list(t.aliases), "asrHint": t.asr_hint} for t in group],
            "cases": [{"line": line, "candidates": [asdict(c) for c in recall(line, group)]} for line in group_lines],
        } for group, group_lines in groups],
    }
    return json.dumps(out, ensure_ascii=False, indent=1) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="X23 offline candidate recall (Python twin of Glossary.Recall)")
    sub = parser.add_subparsers(dest="command", required=True)
    fixtures = sub.add_parser("fixtures", help="write the samples the Swift tests compare against")
    fixtures.add_argument("--check", action="store_true", help="exit 1 if they are out of date")
    args = parser.parse_args(argv)
    text = build_fixture()
    if args.check:
        if not FIXTURE.exists() or FIXTURE.read_text(encoding="utf-8") != text:
            print(f"glossary_recall: {FIXTURE} is out of date; run `fixtures`", file=sys.stderr)
            return 1
        return 0
    FIXTURE.parent.mkdir(parents=True, exist_ok=True)
    FIXTURE.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
