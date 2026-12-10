#!/usr/bin/env python3
"""Who-said-what scores for speaker diarization (X30, ADR-016, docs/asr-evaluation.md §9).

One directory holds the references, one directory per system holds its output, with the same
file names (like asr_eval.py). Each line is one sentence that starts with its speaker label:

    [S1] 那我们下周三上线。
    [S2] 好的。

Labels are only names for "the same person": `[S1]` in a reference and `[发言人 1]` in an output
need not match; the best one-to-one pairing of labels is found first. A line without a label
belongs to nobody. 闻笺's Markdown export is read like asr_eval.py does (only 「## 文字稿」,
without the **00:01:05** times).

The reference sentences and the output sentences need not be split the same way, and the text
may differ (different recognizers). Characters are matched after asr_eval.normalize; each
reference sentence takes the output label that most of its matched characters carry.

Scores per file (§9.2):
    sentence accuracy   reference sentences whose output label maps to their own label
    short accuracy      the same, only sentences of at most 5 characters
    speaker count error output labels minus reference labels (positive: split too much)
    wrong merges        pairs of different reference speakers that each have more than half
                        of their sentences on the same output label

    python diar_eval.py refs offline-default offline-campplus [--json] [--gate]

--gate exits 1 unless every file with 2 to 4 reference speakers reaches sentence accuracy
>= 90 %, has no wrong merge, and every file's speaker count error is within +-1 (§9.4).
DER needs times and is not computed. No audio is read (CLAUDE.md rule 4).
"""
from __future__ import annotations

import argparse
import difflib
import itertools
import json
import re
import sys
from collections import Counter
from dataclasses import asdict, dataclass, field
from pathlib import Path

from asr_eval import _files, normalize, transcript_text

_LABEL = re.compile(r"^\s*\[([^\]\n]+)\]\s*")
SHORT_CHARS = 5
GATE_ACCURACY = 0.90
GATE_COUNT_ERROR = 1
GATE_SPEAKERS = range(2, 5)


@dataclass
class Sentence:
    label: str | None
    text: str  # normalized


def sentences(raw: str) -> list[Sentence]:
    """Non-empty lines as sentences; the label is the leading [..] if there is one."""
    out = []
    for line in raw.splitlines():
        m = _LABEL.match(line)
        label = m.group(1).strip() if m else None
        text = normalize(line[m.end():] if m else line)
        if text:
            out.append(Sentence(label, text))
    return out


def output_labels(reference: list[Sentence], output: list[Sentence]) -> list[str | None]:
    """For each reference sentence, the output label most of its matched characters carry."""
    ref_chars = "".join(s.text for s in reference)
    out_chars = "".join(s.text for s in output)
    out_owner = [s.label for s in output for _ in s.text]
    ref_sentence = [i for i, s in enumerate(reference) for _ in s.text]
    votes: list[Counter] = [Counter() for _ in reference]
    matcher = difflib.SequenceMatcher(None, ref_chars, out_chars, autojunk=False)
    for block in matcher.get_matching_blocks():
        for k in range(block.size):
            label = out_owner[block.b + k]
            if label is not None:
                votes[ref_sentence[block.a + k]][label] += 1
    # Ties go to the label seen first in the output, so the result does not depend on hashing.
    order = {label: i for i, label in enumerate(dict.fromkeys(s.label for s in output))}
    return [min(v, key=lambda lab: (-v[lab], order[lab])) if v else None for v in votes]


def best_mapping(pairs: list[tuple[str, str | None]]) -> dict[str, str]:
    """Output label -> reference label, one to one, matching the most sentences."""
    refs = list(dict.fromkeys(r for r, _ in pairs))
    outs = list(dict.fromkeys(o for _, o in pairs if o is not None))
    counts = Counter((o, r) for r, o in pairs if o is not None)
    if len(outs) <= 8 and len(refs) <= 8:
        best: dict[str, str] = {}
        best_score = -1
        small, large, flipped = (outs, refs, False) if len(outs) <= len(refs) else (refs, outs, True)
        for chosen in itertools.permutations(large, len(small)):
            mapping = {(c if flipped else s): (s if flipped else c) for s, c in zip(small, chosen)}
            score = sum(counts[(o, r)] for o, r in mapping.items())
            if score > best_score:
                best, best_score = mapping, score
        return best
    # Many labels: take the largest overlaps first.
    mapping: dict[str, str] = {}
    for (o, r), _ in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])):
        if o not in mapping and r not in mapping.values():
            mapping[o] = r
    return mapping


@dataclass
class FileResult:
    sentences: int = 0
    correct: int = 0
    short_sentences: int = 0
    short_correct: int = 0
    reference_speakers: int = 0
    output_speakers: int = 0
    wrong_merges: list[list[str]] = field(default_factory=list)
    unlabelled_reference: int = 0

    @property
    def accuracy(self) -> float | None:
        return self.correct / self.sentences if self.sentences else None

    @property
    def short_accuracy(self) -> float | None:
        return self.short_correct / self.short_sentences if self.short_sentences else None

    @property
    def count_error(self) -> int:
        return self.output_speakers - self.reference_speakers

    def passes(self) -> bool:
        if abs(self.count_error) > GATE_COUNT_ERROR:
            return False
        if self.reference_speakers in GATE_SPEAKERS:
            return (self.accuracy or 0) >= GATE_ACCURACY and not self.wrong_merges
        return True


def score_texts(reference_raw: str, output_raw: str) -> FileResult:
    reference = sentences(reference_raw)
    output = sentences(output_raw)
    result = FileResult()
    result.unlabelled_reference = sum(1 for s in reference if s.label is None)
    reference = [s for s in reference if s.label is not None]
    result.reference_speakers = len({s.label for s in reference})
    result.output_speakers = len({s.label for s in output if s.label is not None})
    labels = output_labels(reference, output)
    pairs = [(s.label, o) for s, o in zip(reference, labels)]
    mapping = best_mapping(pairs)
    for s, o in zip(reference, labels):
        ok = o is not None and mapping.get(o) == s.label
        result.sentences += 1
        result.correct += ok
        if len(s.text) <= SHORT_CHARS:
            result.short_sentences += 1
            result.short_correct += ok
    # Wrong merges: where most of each reference speaker's sentences went.
    landing: dict[str, str] = {}
    for ref_label in dict.fromkeys(s.label for s in reference):
        got = Counter(o for r, o in pairs if r == ref_label)
        total = sum(got.values())
        top = [(o, n) for o, n in got.items() if o is not None and n * 2 > total]
        if top:
            landing[ref_label] = top[0][0]
    for a, b in itertools.combinations(landing, 2):
        if landing[a] == landing[b]:
            result.wrong_merges.append([a, b])
    return result


@dataclass
class SystemResult:
    system: str
    per_file: dict[str, FileResult] = field(default_factory=dict)
    missing: list[str] = field(default_factory=list)

    def totals(self) -> FileResult:
        t = FileResult()
        for r in self.per_file.values():
            t.sentences += r.sentences
            t.correct += r.correct
            t.short_sentences += r.short_sentences
            t.short_correct += r.short_correct
            t.wrong_merges += r.wrong_merges
        return t

    def passes(self) -> bool:
        return not self.missing and bool(self.per_file) and all(r.passes() for r in self.per_file.values())


def score(reference_dir: Path, system_dir: Path) -> SystemResult:
    references = _files(reference_dir)
    if not references:
        raise ValueError(f"no .txt or .md references in {reference_dir}")
    outputs = _files(system_dir)
    result = SystemResult(system=system_dir.name)
    for name, path in references.items():
        if name not in outputs:
            result.missing.append(name)
            continue
        result.per_file[name] = score_texts(transcript_text(path), transcript_text(outputs[name]))
    return result


def _pct(value: float | None) -> str:
    return "—" if value is None else f"{value * 100:.1f}%"


def markdown(results: list[SystemResult]) -> str:
    lines = [
        "| 系统 | 文件 | 句级归属 | 短句归属 | 参考人数 | 输出人数 | 人数误差 | 错并 | 判定 |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    for res in results:
        for name, r in res.per_file.items():
            lines.append(
                f"| {res.system} | {name} | {r.correct}/{r.sentences} {_pct(r.accuracy)} "
                f"| {r.short_correct}/{r.short_sentences} {_pct(r.short_accuracy)} "
                f"| {r.reference_speakers} | {r.output_speakers} | {r.count_error:+d} "
                f"| {len(r.wrong_merges)} | {'通过' if r.passes() else '不通过'} |"
            )
        for name in res.missing:
            lines.append(f"| {res.system} | {name} | 缺文件 | | | | | | 不通过 |")
        t = res.totals()
        lines.append(
            f"| {res.system} | 合计 | {t.correct}/{t.sentences} {_pct(t.accuracy)} "
            f"| {t.short_correct}/{t.short_sentences} {_pct(t.short_accuracy)} | | | "
            f"| {len(t.wrong_merges)} | {'通过' if res.passes() else '不通过'} |"
        )
    return "\n".join(lines)


def as_json(results: list[SystemResult]) -> str:
    def one(r: FileResult) -> dict:
        d = asdict(r)
        d.update(accuracy=r.accuracy, short_accuracy=r.short_accuracy, count_error=r.count_error, passes=r.passes())
        return d

    return json.dumps(
        [{"system": res.system, "passes": res.passes(), "missing": res.missing,
          "files": {n: one(r) for n, r in res.per_file.items()}} for res in results],
        ensure_ascii=False, indent=2,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("references", type=Path)
    parser.add_argument("systems", type=Path, nargs="+")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--gate", action="store_true", help="exit 1 unless every system passes §9.4")
    args = parser.parse_args(argv)
    results = [score(args.references, d) for d in args.systems]
    print(as_json(results) if args.json else markdown(results))
    if args.gate and not all(r.passes() for r in results):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
