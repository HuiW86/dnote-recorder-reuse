"""voiceprint_eval: X38 threshold evaluation (ADR-018, docs/asr-evaluation.md §9.5). Numbers only."""
import voiceprint_eval as V

LOG = """2026-12-12 10:00:00 [voice] voiceprint-scores rec=aaaa0001 speaker=0 speech_ms=40000 11111111=0.9000 22222222=0.3000
2026-12-12 10:00:00 [voice] voiceprint-scores rec=aaaa0001 speaker=1 speech_ms=40000 11111111=0.4000 22222222=0.6000
2026-12-12 10:00:00 [voice] voiceprint-scores rec=aaaa0001 speaker=2 speech_ms=40000 11111111=0.7500 22222222=0.2000
other line
2026-12-12 10:01:00 [voice] voiceprint-scores rec=bbbb0002 speaker=0 speech_ms=10000 11111111=0.9500
"""
TRUTH = """rec,speaker,person
# comment
aaaa0001,0,11111111
aaaa0001,1,22222222
aaaa0001,2,
bbbb0002,0,11111111
"""


def test_reads_lines_and_truth():
    runs = V.read_log(LOG)
    assert set(runs) == {"aaaa0001", "bbbb0002"}
    assert runs["aaaa0001"][1].scores == {"11111111": 0.4, "22222222": 0.6}
    assert V.read_truth(TRUTH)[("aaaa0001", 2)] is None


def test_a_later_run_replaces_the_earlier():
    runs = V.read_log(LOG + "x voiceprint-scores rec=aaaa0001 speaker=0 speech_ms=1 11111111=0.1000\n")
    assert list(runs["aaaa0001"]) == [0]


def test_same_decisions_as_the_app():
    runs = V.read_log(LOG)
    # Speaker 0 takes 1111 (closest pair); speaker 2 cannot have it again; speaker 1 is only
    # suggested (0.6 < 0.7); the short speaker of bbbb is at most suggested.
    assert V.match(runs["aaaa0001"], 0.70, 0.50, 0.05) == {0: ("11111111", "auto"), 1: ("22222222", "suggested")}
    assert V.match(runs["bbbb0002"], 0.70, 0.50, 0.05) == {0: ("11111111", "suggested")}
    # Two people too close: suggested only.
    close = {0: V.Speaker("r", 0, 40000, {"a": 0.90, "b": 0.88})}
    assert V.match(close, 0.70, 0.50, 0.05) == {0: ("a", "suggested")}


def test_scores_and_sweep():
    runs, truth = V.read_log(LOG), V.read_truth(TRUTH)
    r = V.score(runs, truth, 0.70, 0.50, 0.05)
    assert (r.speakers, r.known, r.auto_named, r.auto_wrong, r.suggested, r.suggested_right) == (4, 3, 1, 0, 2, 2)
    assert r.covered == 1.0 and r.strangers_named == 0
    # Lower the bar: the stranger (speaker 2, 0.75 to 1111) would only get a name if 1111 were free.
    _, best = V.sweep(runs, truth, 0.50, 0.05, 0.02)
    assert best is not None and best.auto == 0.5
    assert best.auto_wrong == 0


def test_gate(tmp_path):
    log, truth = tmp_path / "d.log", tmp_path / "t.csv"
    log.write_text(LOG, encoding="utf-8")
    truth.write_text(TRUTH.replace("aaaa0001,0,11111111", "aaaa0001,0,22222222"), encoding="utf-8")
    assert V.main([str(log), str(truth), "--gate"]) == 1  # speaker 0 named 1111 automatically, wrongly
    assert V.main([str(log), str(truth)]) == 0
    assert V.main([str(tmp_path / "none"), str(truth)]) == 2
