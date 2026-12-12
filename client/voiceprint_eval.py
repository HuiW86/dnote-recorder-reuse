#!/usr/bin/env python3
"""How well 声纹认人 names speakers, and where its thresholds should be (X38, ADR-018 decisions
4 and 10, docs/asr-evaluation.md §9.5).

Reads the `voiceprint-scores` lines that 闻笺 writes to its diagnostics log each time it tells
speakers apart with 声纹认人 on (short ids, speech length and similarities; no names, no
embeddings), and a truth file saying who each speaker really is:

    rec,speaker,person
    abcdef01,0,11111111      # speaker 0 of that recording is the person with id 11111111…
    abcdef01,1,              # speaker 1 is someone with no voiceprint

Decisions repeat VoiceprintMatcher.match(scores:) in the app exactly (bands, one person per
speaker, closest pair first, margin, short speech at most suggested); change both together.

    python voiceprint_eval.py diagnostics.log truth.csv [--auto 0.70 --suggest 0.50 --margin 0.05]
                              [--sweep] [--max-wrong 0.02] [--json] [--gate]

Scores:
    auto wrong rate     automatic names that are wrong / automatic names (the one to keep low)
    auto recall         speakers with a voiceprint named automatically and rightly / such speakers
    covered             the same, counting right suggestions too
    strangers named     speakers with no voiceprint that got a name (auto or suggested)

--sweep tries automatic thresholds from 0.50 to 0.95 and reports the lowest that keeps the auto
wrong rate within --max-wrong. --gate exits 1 when the given thresholds do not.
"""
from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

STEADY_SPEECH_MS = 30_000
_LINE = re.compile(r"voiceprint-scores rec=(\w+) speaker=(\d+) speech_ms=(\d+)((?: \w+=[-\d.]+)*)")


@dataclass
class Speaker:
    rec: str
    speaker: int
    speech_ms: int
    scores: dict[str, float]


def read_log(text: str) -> dict[str, dict[int, Speaker]]:
    """Speakers by recording. A recording told apart again replaces its earlier lines."""
    runs: dict[str, dict[int, Speaker]] = {}
    for line in text.splitlines():
        m = _LINE.search(line)
        if not m:
            continue
        rec, speaker, speech = m.group(1), int(m.group(2)), int(m.group(3))
        scores = {k: float(v) for k, v in (pair.split("=") for pair in m.group(4).split())}
        current = runs.setdefault(rec, {})
        if speaker in current:  # a new run of the same recording
            current = runs[rec] = {}
        current[speaker] = Speaker(rec, speaker, speech, scores)
    return runs


def read_truth(text: str) -> dict[tuple[str, int], str | None]:
    out = {}
    for row in csv.DictReader(line for line in text.splitlines() if not line.lstrip().startswith("#")):
        person = (row.get("person") or "").split("#")[0].strip().lower()
        out[(row["rec"].strip().lower(), int(row["speaker"]))] = person or None
    return out


def match(speakers: dict[int, Speaker], auto: float, suggest: float, margin: float) -> dict[int, tuple[str, str]]:
    """speaker -> (person, "auto" | "suggested"), as the app decides."""
    pairs = [(s.speaker, p, v) for s in speakers.values() for p, v in s.scores.items()]
    pairs.sort(key=lambda x: (-x[2], x[0], x[1].upper()))
    out: dict[int, tuple[str, str]] = {}
    taken: set[str] = set()
    for speaker, person, value in pairs:
        if value < suggest or speaker in out or person in taken:
            continue
        others = [v for p, v in speakers[speaker].scores.items() if p != person]
        runner_up = max(others) if others else -1.0
        clear = value - runner_up >= margin
        tentative = speakers[speaker].speech_ms < STEADY_SPEECH_MS
        sure = value >= auto and clear and not tentative
        out[speaker] = (person, "auto" if sure else "suggested")
        taken.add(person)
    return out


@dataclass
class Result:
    auto: float
    suggest: float
    margin: float
    speakers: int = 0
    known: int = 0
    auto_named: int = 0
    auto_wrong: int = 0
    auto_right: int = 0
    suggested: int = 0
    suggested_right: int = 0
    strangers_named: int = 0
    unlabelled: int = 0

    @property
    def auto_wrong_rate(self) -> float:
        return self.auto_wrong / self.auto_named if self.auto_named else 0.0

    @property
    def auto_recall(self) -> float:
        return self.auto_right / self.known if self.known else 0.0

    @property
    def covered(self) -> float:
        return (self.auto_right + self.suggested_right) / self.known if self.known else 0.0


def score(runs, truth, auto: float, suggest: float, margin: float) -> Result:
    r = Result(auto, suggest, margin)
    for rec, speakers in runs.items():
        decided = match(speakers, auto, suggest, margin)
        for number, s in speakers.items():
            if (rec, number) not in truth:
                r.unlabelled += 1
                continue
            r.speakers += 1
            who = truth[(rec, number)]
            known = who is not None and who in s.scores
            r.known += known
            got = decided.get(number)
            if got is None:
                continue
            person, kind = got
            right = person == who
            if who is None or not known:
                r.strangers_named += 1
            if kind == "auto":
                r.auto_named += 1
                r.auto_right += right
                r.auto_wrong += not right
            else:
                r.suggested += 1
                r.suggested_right += right
    return r


def sweep(runs, truth, suggest: float, margin: float, max_wrong: float) -> tuple[list[Result], Result | None]:
    results = [score(runs, truth, t / 100, min(suggest, t / 100), margin) for t in range(50, 96)]
    ok = [r for r in results if r.auto_named and r.auto_wrong_rate <= max_wrong]
    return results, (ok[0] if ok else None)


def _row(r: Result) -> str:
    return (f"auto {r.auto:.2f} suggest {r.suggest:.2f}: auto wrong {r.auto_wrong}/{r.auto_named} "
            f"({r.auto_wrong_rate:.1%}), auto recall {r.auto_recall:.1%}, covered {r.covered:.1%}, "
            f"strangers named {r.strangers_named}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("log", type=Path)
    ap.add_argument("truth", type=Path)
    ap.add_argument("--auto", type=float, default=0.70)
    ap.add_argument("--suggest", type=float, default=0.50)
    ap.add_argument("--margin", type=float, default=0.05)
    ap.add_argument("--max-wrong", type=float, default=0.02)
    ap.add_argument("--sweep", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--gate", action="store_true")
    a = ap.parse_args(argv)
    if not a.log.is_file() or not a.truth.is_file():
        print("voiceprint_eval: log or truth file missing", file=sys.stderr)
        return 2
    runs = read_log(a.log.read_text(encoding="utf-8", errors="replace"))
    truth = read_truth(a.truth.read_text(encoding="utf-8"))
    result = score(runs, truth, a.auto, a.suggest, a.margin)
    best = None
    if a.sweep:
        _, best = sweep(runs, truth, a.suggest, a.margin, a.max_wrong)
    if a.json:
        out = {"result": asdict(result) | {"auto_wrong_rate": result.auto_wrong_rate,
                                            "auto_recall": result.auto_recall, "covered": result.covered}}
        if a.sweep:
            out["lowest_auto_within_max_wrong"] = best.auto if best else None
        print(json.dumps(out, ensure_ascii=False, indent=2))
    else:
        print(_row(result))
        if result.unlabelled:
            print(f"{result.unlabelled} speakers have no row in the truth file and are left out")
        if a.sweep:
            print("lowest auto threshold within max wrong: " + (_row(best) if best else "none (use suggest only)"))
    passed = result.auto_wrong_rate <= a.max_wrong
    return 1 if a.gate and not passed else 0


if __name__ == "__main__":
    sys.exit(main())
