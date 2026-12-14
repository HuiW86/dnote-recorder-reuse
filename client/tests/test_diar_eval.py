"""diar_eval: who-said-what scores for X30 (ADR-016, docs/asr-evaluation.md §9). Text only."""
import json

import diar_eval as D

REF = """[S1] 那我们下周三上线，大家有没有问题。
[S2] 好的。
[S1] 测试那边准备好了吗。
[S2] 准备好了，回归跑完了。
[S1] 那就这么定。
"""


def test_reads_labels_and_skips_empty_lines():
    s = D.sentences("[S1] 你好。\n\n没有标签的一句\n[发言人 2]  好的！\n")
    assert [(x.label, x.text) for x in s] == [("S1", "你好"), (None, "没有标签的一句"), ("发言人 2", "好的")]


def test_same_labels_under_other_names_score_full():
    out = REF.replace("[S1]", "[发言人 2]").replace("[S2]", "[发言人 1]")
    r = D.score_texts(REF, out)
    assert (r.correct, r.sentences) == (5, 5)
    assert r.count_error == 0 and r.wrong_merges == [] and r.passes()


def test_short_sentences_counted_apart():
    # The output gives the short 「好的」 to the speaker who was talking (a typical miss).
    out = REF.replace("[S2] 好的。", "[S1] 好的。")
    r = D.score_texts(REF, out)
    assert (r.correct, r.sentences) == (4, 5)
    assert (r.short_correct, r.short_sentences) == (1, 2)  # 「好的」 wrong, 「那就这么定」 right
    assert not r.passes()  # 80 % < 90 % with 2 speakers


def test_everyone_on_one_label_is_a_wrong_merge():
    out = "\n".join("[A] " + line[5:] for line in REF.splitlines())
    r = D.score_texts(REF, out)
    assert r.wrong_merges == [["S1", "S2"]]
    assert r.count_error == -1
    assert not r.passes()


def test_split_speaker_is_count_error_not_merge():
    out = REF.replace("[S1] 那就这么定。", "[S3] 那就这么定。")
    r = D.score_texts(REF, out)
    assert r.count_error == 1 and r.wrong_merges == []
    assert (r.correct, r.sentences) == (4, 5)


def test_output_split_differently_and_misrecognised_still_scores():
    out = ("[X] 那我们下周三上线\n[X] 大家有没有问题\n[Y] 好的\n"
           "[X] 测试那边准备好了吗\n[Y] 准备好了回归跑完了\n[X] 那就这么定")
    assert D.score_texts(REF, out).correct == 5
    # A few wrong characters do not move the label.
    assert D.score_texts(REF, out.replace("回归", "会归")).correct == 5


def test_unlabelled_output_counts_wrong():
    r = D.score_texts(REF, "\n".join(line[5:] for line in REF.splitlines()))
    assert r.correct == 0 and r.output_speakers == 0


def test_more_than_four_speakers_only_checks_count():
    ref = "\n".join(f"[S{i}] 第{i}位发言人在讲话。" for i in range(1, 6))
    out = "\n".join(f"[A] 第{i}位发言人在讲话。" if i < 3 else f"[B{i}] 第{i}位发言人在讲话。" for i in range(1, 6))
    r = D.score_texts(ref, out)
    assert r.wrong_merges == [["S1", "S2"]] and r.count_error == -1
    assert r.passes()  # ≥ 5 speakers: accuracy and merges are recorded, not gated


def test_many_labels_fall_back_to_greedy():
    ref = "\n".join(f"[S{i}] 第{i}句话内容。" for i in range(10))
    out = "\n".join(f"[O{9 - i}] 第{i}句话内容。" for i in range(10))
    assert D.score_texts(ref, out).correct == 10


def test_cli_table_json_and_gate(tmp_path, capsys):
    refs, good, bad = tmp_path / "refs", tmp_path / "good", tmp_path / "bad"
    for d in (refs, good, bad):
        d.mkdir()
    (refs / "m.txt").write_text(REF, encoding="utf-8")
    (good / "m.md").write_text("# t\n\n## 文字稿\n\n" + "\n".join(
        f"**00:00:0{i}** {line}" for i, line in enumerate(REF.splitlines())) + "\n\n## 其他\n[S9] 不算\n",
        encoding="utf-8")
    (bad / "m.txt").write_text(REF.replace("[S2]", "[S1]"), encoding="utf-8")
    assert D.main([str(refs), str(good), "--gate"]) == 0
    assert "| good | m | 5/5 100.0%" in capsys.readouterr().out
    assert D.main([str(refs), str(bad), "--gate"]) == 1
    capsys.readouterr()
    assert D.main([str(refs), str(good), str(tmp_path / "refs"), "--json"]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data[0]["passes"] and data[0]["files"]["m"]["accuracy"] == 1.0


def test_missing_file_fails_gate(tmp_path):
    refs, sys_dir = tmp_path / "refs", tmp_path / "sys"
    refs.mkdir()
    sys_dir.mkdir()
    (refs / "m.txt").write_text(REF, encoding="utf-8")
    assert D.main([str(refs), str(sys_dir), "--gate"]) == 1
