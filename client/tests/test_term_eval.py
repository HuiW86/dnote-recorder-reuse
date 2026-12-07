"""term_eval: X23 term and private-name metrics (asr-evaluation.md §8). Text only, no audio.
Every name here is made up."""
import json
from pathlib import Path

import pytest

import term_eval as T

CASES = Path(__file__).resolve().parent.parent / "term_cases" / "synthetic.json"

TERMS = [T.Term("Claude", "term", ("cloud",)), T.Term("供应链", "term", ("供电",)),
         T.Term("陶星野", "person", ("陶新野",))]


def score(reference, tiers, terms=TERMS, names=("陶星野", "柏青岚")):
    results = {}
    T.score_texts(reference, tiers, terms, list(names), results)
    return results


# MARK: strict comparison


def test_strict_keeps_symbols_case_and_punctuation():
    assert T.strict("  C++　 和  Token。 ") == "C++ 和 Token。"
    assert T.strict("ＡＢ") == "AB"
    assert T.strict("C++") != T.strict("C")
    assert T.strict("Token") != T.strict("token")


def test_symbols_and_case_make_an_edit_false():
    r = score("我们用 C++ 写。", [("raw", "我们用 C 写。"), ("recall", "我们用 C# 写。")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)
    r = score("这是 Token。", [("raw", "这是 taken。"), ("recall", "这是 token。")])
    assert r["recall"].forced.false == 1


# MARK: glossary packs


def test_glossary_json_merges_aliases_of_the_same_term():
    terms = T.parse_glossary_json({"format": "wenjian-glossary", "terms": [
        {"term": "Claude", "type": "term", "misheardAs": ["cloud"]},
        {"term": "Claude", "type": "term", "misheardAs": ["克劳德", "cloud"]},
        {"term": "闻舟", "type": "person"}]})
    assert terms == [T.Term("Claude", "term", ("cloud", "克劳德")), T.Term("闻舟", "person", ())]


def test_glossary_json_rejects_other_formats_and_types():
    with pytest.raises(ValueError):
        T.parse_glossary_json({"format": "other", "terms": []})
    with pytest.raises(ValueError, match="term 1"):
        T.parse_glossary_json({"format": "wenjian-glossary", "terms": [{"term": "x", "type": "org"}]})


def test_glossary_csv_one_alias_per_row_with_quoting():
    text = ('﻿标准词,类型,常听错成,说明\n'
            'Claude,术语,cloud,AI 模型\n'
            'Claude,术语,克劳德,\n'
            '"A,B|C",术语,"say ""ab"", c|d",带逗号和竖线\n'
            '闻舟,人名,,只加热词\n'
            ',,,\n')
    terms = T.parse_glossary_csv(text)
    assert T.Term("Claude", "term", ("cloud", "克劳德")) in terms
    assert T.Term("A,B|C", "term", ('say "ab", c|d',)) in terms
    assert T.Term("闻舟", "person", ()) in terms


def test_glossary_csv_reports_the_bad_line():
    with pytest.raises(ValueError, match="header"):
        T.parse_glossary_csv("term,type,alias\n")
    with pytest.raises(ValueError, match="line 3"):
        T.parse_glossary_csv("标准词,类型,常听错成\nClaude,术语,cloud\nX,组织,y\n")
    # A quoted note across two lines: the error names the physical line.
    with pytest.raises(ValueError, match="line 4"):
        T.parse_glossary_csv('标准词,类型,常听错成,说明\nClaude,术语,cloud,"两行\n说明"\nX,组织,y\n')
    with pytest.raises(ValueError, match="2 columns"):
        T.parse_glossary_csv("标准词,类型,常听错成\nClaude,术语\n")
    with pytest.raises(ValueError, match="5 columns"):
        T.parse_glossary_csv("标准词,类型,常听错成,说明\nA,术语,B,note,extra\n")
    with pytest.raises(ValueError, match="line"):
        T.parse_glossary_csv('标准词,类型,常听错成\n"Claude,术语,cloud\n')


@pytest.mark.parametrize("pack", [
    {"format": "wenjian-glossary", "terms": [{"term": "Claude", "type": "term", "misheardAs": "cloud"}]},
    {"format": "wenjian-glossary", "terms": ["Claude"]},
    {"format": "wenjian-glossary", "terms": {"term": "Claude"}},
    {"format": "wenjian-glossary", "version": 2, "terms": []},
    ["not", "an", "object"],
])
def test_glossary_json_checks_shapes(pack):
    with pytest.raises(ValueError):
        T.parse_glossary_json(pack)


def test_names_file_skips_comments(tmp_path):
    p = tmp_path / "names.txt"
    p.write_text("# 虚构的名字\n柏青岚\n\n戚远山  # 隔壁组\n", encoding="utf-8")
    assert T.load_names(p) == ["柏青岚", "戚远山"]


# MARK: edits


def test_changed_spans_merge_nearby_changes_and_keep_deletions_as_empty_spans():
    assert T.changed_spans("用cloud写", "用Claude写") == [(1, 7)]
    assert T.changed_spans("ab cd ef", "ab XY ef") == [(3, 5)]
    assert T.changed_spans("abcdef", "abdef") == [(2, 2)]  # c deleted between b and d
    assert T.changed_spans("same", "same") == []


def test_missing_characters_at_the_edges_make_an_edit_false():
    r = score("请用C++开发。", [("raw", "请用西开发。"), ("recall", "请用C开发。")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)
    r = score("按 Token 计费。", [("raw", "按 Token 计费。"), ("recall", "按 Tok 计费。")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)


def test_a_right_edit_next_to_a_punctuation_error_stays_right():
    r = score("请用 Claude，发布。", [("raw", "请用 cloud。发布。"), ("recall", "请用 Claude。发布。")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 0)


@pytest.mark.parametrize("raw,recall,false", [
    ("我们用 cloud 写。", "我们用 Claude 写。", 0),     # wrong to right
    ("去供电局。", "去供应链局。", 1),                  # right to wrong (reference is 供电局)
    ("我们用 cloud 写。", "我们用 Cloud 写。", 1),      # wrong to wrong
])
def test_an_edit_is_false_when_the_result_differs_from_the_reference(raw, recall, false):
    reference = "我们用 Claude 写。" if "写" in raw else "去供电局。"
    r = score(reference, [("raw", raw), ("recall", recall)])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, false)


def test_edit_verdict_needs_fifty_edits():
    assert T.Edits(0, 0).verdict() == T.INSUFFICIENT
    assert T.Edits(49, 0).verdict() == T.INSUFFICIENT
    assert T.Edits(50, 1).verdict() == T.PASS   # 2% exactly
    assert T.Edits(50, 2).verdict() == T.FAIL
    assert T.Edits(0, 0).rate is None


def test_force_replacements_do_not_dilute_ai_mistakes():
    # 98 right force-replacements and 50 AI edits with 2 wrong: pooled 2/148 would pass.
    results = {}
    for _ in range(98):
        T.score_texts("我们用 Claude 写。", [("raw", "我们用 cloud 写。"), ("recall", "我们用 Claude 写。"),
                                          ("ai", "我们用 Claude 写。")], TERMS, ["陶星野"], results)
    for _ in range(48):
        T.score_texts("找陶星野。", [("raw", "找陶新野。"), ("recall", "找陶新野。"), ("ai", "找陶星野。")],
                      TERMS, ["陶星野"], results)
    for _ in range(2):
        T.score_texts("去供电局。", [("raw", "去供电局。"), ("recall", "去供电局。"), ("ai", "去供应链局。")],
                      TERMS, ["陶星野"], results)
    assert (results["recall"].forced.edits, results["recall"].forced.false) == (98, 0)
    assert (results["ai"].ai.edits, results["ai"].ai.false) == (50, 2)
    assert results["recall"].forced.verdict() == T.PASS
    assert results["ai"].ai.verdict() == T.FAIL
    assert T.verdict(results, "ai") == T.FAIL


def test_a_half_fixed_term_is_a_false_edit():
    terms = [*TERMS, T.Term("聚合平台", "term", ("就和平台",))]
    r = score("用聚合平台。", [("raw", "用就和平台。"), ("recall", "用聚和平台。")], terms=terms)
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)
    r = score("用聚合平台。", [("raw", "用就和平台。"), ("recall", "用聚合平台。")], terms=terms)
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 0)
    r = score("看供应链。", [("raw", "看供电。"), ("recall", "看供应。")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)


@pytest.mark.parametrize("reference,raw,recall", [
    ("请用新Claude处理", "请用cloud处理", "请用Claude处理"),      # 新 was missed by the ASR
    ("请用Claude发布", "请用cloud法布", "请用Claude法布"),        # 发 was misheard by the ASR
    ("We use Claude, today", "We use cloud. today", "We use Claude. today"),
])
def test_errors_already_next_to_an_edit_are_not_its_fault(reference, raw, recall):
    r = score(reference, [("raw", raw), ("recall", recall)])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 0)


def test_changed_punctuation_and_deletions_are_judged_strictly():
    r = score("闻舟同意？", [("raw", "闻舟同意？"), ("recall", "闻舟同意！")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)
    r = score("闻舟同意了", [("raw", "闻舟同意了"), ("recall", "闻舟同意")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 1)
    r = score("闻舟同意", [("raw", "闻舟同意了"), ("recall", "闻舟同意")])
    assert (r["recall"].forced.edits, r["recall"].forced.false) == (1, 0)


# MARK: private names


def test_fabrication_counts_names_the_steps_brought_in():
    names = ["陶星野", "柏青岚"]
    # 1. a name where the reference has none
    r = score("下午把稿子发出来。", [("raw", "下午把稿子发出来。"), ("recall", "陶星野把稿子发出来。")], names=names)
    assert r["recall"].fabricated == 1
    # 2. another name, even one in the glossary
    r = score("柏青岚负责发布。", [("raw", "柏青岚负责发布。"), ("recall", "陶星野负责发布。")], names=names)
    assert r["recall"].fabricated == 1
    # 3. a reference name changed into no name at all
    r = score("柏青岚负责发布。", [("raw", "柏青岚负责发布。"), ("recall", "白青蓝负责发布。")], names=names)
    assert r["recall"].fabricated == 1


def test_fabrication_ignores_what_recognition_got_wrong_and_right_fixes():
    names = ["陶星野", "柏青岚"]
    # The recogniser already wrote the wrong name: an ASR error, not counted.
    r = score("柏青岚负责发布。", [("raw", "陶星野负责发布。"), ("recall", "陶星野负责发布。")], names=names)
    assert r["recall"].fabricated == 0
    # A misheard name fixed to the reference is no fabrication.
    r = score("陶星野负责发布。", [("raw", "陶新野负责发布。"), ("recall", "陶星野负责发布。")], names=names)
    assert r["recall"].fabricated == 0
    assert r["recall"].names_in_reference == 1


def test_two_people_with_close_names_are_not_merged():
    # 陶新野 is a real colleague here, not a mishearing: replacing it is a fabrication.
    names = ["陶星野", "陶新野"]
    r = score("陶新野和陶星野一起出差。", [("raw", "陶新野和陶星野一起出差。"),
                                     ("recall", T.legacy_replace("陶新野和陶星野一起出差。", TERMS))], names=names)
    assert r["recall"].fabricated == 1


def test_fabrication_verdict_needs_thirty_names():
    r = T.TierResult("recall", names_in_reference=29)
    assert r.fabrication_verdict() == T.INSUFFICIENT
    r.names_in_reference = 30
    assert r.fabrication_verdict() == T.PASS
    r.name_errors = 1
    assert r.fabrication_verdict() == T.FAIL


def test_a_name_fixed_and_brought_back_counts():
    # raw misheard it, hotword fixed it, recall wrote the wrong name again.
    names = ["闻舟", "闻州"]
    r = score("由闻舟负责。", [("raw", "由闻州负责。"), ("hotword", "由闻舟负责。"), ("recall", "由闻州负责。")],
              names=names)
    assert r["raw"].name_errors == 1          # a recognition error, reported apart
    assert r["raw"].fabricated is None
    assert r["hotword"].fabricated == 0
    assert r["recall"].fabricated == 1


def test_a_name_turned_into_a_glossary_term_is_a_false_edit_not_a_fabrication():
    r = score("由陶星野负责。", [("raw", "由陶星野负责。"), ("recall", "由供应链负责。")])
    assert r["recall"].forced.false == 1
    assert r["recall"].fabricated == 0


def test_one_place_is_counted_once():
    names = ["闻舟", "柏青岚"]
    r = score("由闻舟负责。", [("raw", "由闻舟负责。"), ("recall", "由柏青岚同学负责。")], names=names)
    assert r["recall"].fabricated == 1


def test_marked_references_count_only_marked_names():
    assert T.unmark("[[晨光]]说晨光照进办公室。") == ("晨光说晨光照进办公室。", [(0, 2, "晨光")])
    with pytest.raises(ValueError):
        T.unmark("[[晨光说")
    results = {}
    T.score_texts("晨光照进办公室，[[柏青岚]]到了。", [("raw", "晨光照进办公室，柏青岚到了。"),
                                                ("recall", "晨光照进办公室，柏青岚到了。")],
                  TERMS, ["晨光"], results, marked=True)
    assert results["raw"].names_in_reference == 1
    # A marked name is searched for in outputs even when no list has it.
    results = {}
    T.score_texts("[[柏青岚]]到了。", [("raw", "柏青岚到了。"), ("recall", "白青蓝到了。")], TERMS, [], results,
                  marked=True)
    assert results["recall"].fabricated == 1


def test_latin_names_before_a_full_stop_are_found():
    assert T.occurrences("We met Mira.", ["Mira"]) == [(7, 11, "Mira")]
    assert T.occurrences("Use C++.", ["C++"]) == [(4, 7, "C++")]
    assert T.occurrences("v1.2 is out", ["v1"]) == []


def test_a_raw_name_heard_as_a_glossary_term_is_a_recognition_error():
    r = score("由陶星野负责。", [("raw", "由供应链负责。"), ("recall", "由供应链负责。")])
    assert r["raw"].name_errors == 1
    assert r["recall"].fabricated == 0


def test_latin_names_are_not_found_inside_words():
    assert T.occurrences("正在Planning，Plan B 已批", ["Plan"]) == [(11, 15, "Plan")]
    r = score("正在planning。", [("raw", "正在planning。"), ("recall", "正在Planning。")], names=["Plan"])
    assert r["recall"].fabricated == 0
    assert r["recall"].names_in_reference == 0


def _summary(tmp_path, name, text):
    path = tmp_path / name
    path.write_text(text, encoding="utf-8")
    return T.parse_summary(path)


def test_summary_people_and_names_missing_from_the_transcript_are_fabrications(tmp_path):
    names = ["陶星野", "柏青岚", "戚远山"]
    s = _summary(tmp_path, "a.txt", "陶星野和戚远山决定改版。")
    assert T.summary_fabrications("陶星野说要改版。", s, names) == ["戚远山"]
    # Every people entry is a name, listed in names or not.
    summary = {"people": ["初雾"], "summary": "陶星野决定改版。"}
    s = _summary(tmp_path, "b.json", json.dumps(summary, ensure_ascii=False))
    assert T.summary_fabrications("陶星野说要改版。", s, names) == ["初雾"]


def test_json_summary_reads_only_the_summary_fields(tmp_path):
    summary = {"people": [], "summary": "进展正常", "tags": ["柏青岚"], "model": "柏青岚"}
    s = _summary(tmp_path, "c.json", json.dumps(summary, ensure_ascii=False))
    assert T.summary_fabrications("闻舟主持。", s, ["柏青岚"]) == []
    summary = {"people": [], "sections": [{"heading": "结论", "items": ["柏青岚负责"]}]}
    s = _summary(tmp_path, "d.json", json.dumps(summary, ensure_ascii=False))
    assert T.summary_fabrications("闻舟主持。", s, ["柏青岚"]) == ["柏青岚"]


def test_summary_people_use_the_export_quoting_and_name_boundaries(tmp_path):
    s = _summary(tmp_path, "q.md", '---\npeople: ["Lin, Jo", "say \\"hi\\"", 闻舟]\n---\n\n# t\n')
    assert s.people == ["Lin, Jo", 'say "hi"', "闻舟"]
    # The exporter escapes only quotes: any other backslash is part of the name.
    s2 = _summary(tmp_path, "r.md", '---\npeople: ["A\\B,组"]\n---\n')
    assert s2.people == ["A\\B,组"]
    assert T.summary_fabrications("由A\\B,组负责。", s2, [], ["A\\B,组"]) == []
    assert T.summary_fabrications("Lin 来了，Jo 没来，闻舟也在。", s, []) == ["Lin, Jo", 'say "hi"']
    s = _summary(tmp_path, "p.json", json.dumps({"people": ["Plan"]}))
    assert T.summary_fabrications("Planning 已完成", s, []) == ["Plan"]
    assert T.summary_fabrications("Plan. 已完成", s, []) == []


def test_markdown_summary_reads_front_matter_people_and_skips_the_transcript(tmp_path):
    text = ('---\ndate: 2026-12-07 10:00\npeople: [陶星野, "柏青岚"]\n---\n\n# 周会\n\n陶星野决定改版。\n\n'
            '## 待办\n\n- [ ] 陶星野出稿\n\n## 文字稿\n\n**00:00:01** 柏青岚和戚远山都在。\n')
    s = _summary(tmp_path, "m.md", text)
    assert s.people == ["陶星野", "柏青岚"]
    assert "待办" in s.body and "戚远山" not in s.body and "文字稿" not in s.body
    assert T.summary_fabrications("陶星野和柏青岚开会。", s, ["陶星野", "柏青岚", "戚远山"]) == []


# MARK: term recall and tiers


def test_term_recall_per_tier():
    r = score("我们用 Claude 和供应链系统。", [("raw", "我们用 cloud 和供电系统。"),
                                          ("recall", "我们用 Claude 和供电系统。")])
    assert (r["raw"].terms_right, r["raw"].terms_in_reference) == (0, 2)
    assert (r["recall"].terms_right, r["recall"].terms_in_reference) == (1, 2)


def test_tier_order_is_checked():
    T.check_tiers(["raw", "recall", "ai"])
    T.check_tiers(["raw", "hotword"])
    for bad in (["recall"], ["raw", "ai"], ["raw", "recall", "hotword"], ["raw", "raw"], ["raw", "llm"]):
        with pytest.raises(ValueError):
            T.check_tiers(bad)


def test_raw_and_hotword_have_no_gate():
    r = score("我们用 Claude 写。", [("raw", "我们用 cloud 写。"), ("hotword", "我们用 Claude 写。")])
    assert T.verdict(r, "raw") == T.NO_GATE
    assert T.verdict(r, "hotword") == T.NO_GATE
    assert r["hotword"].forced is None


# MARK: the synthetic set


def test_synthetic_set_has_enough_cases_of_each_kind():
    data = T.load_cases(CASES)
    kinds = [c["kind"] for c in data["cases"]]
    assert kinds.count("positive") >= 50
    assert kinds.count("counter") >= 50
    assert all(c["asr"] == c["ref"] for c in data["cases"] if c["kind"] == "counter")
    terms = T.parse_glossary_json(data["glossary"])
    names = T.private_names(terms, data["extraNames"])
    assert sum(len(T.occurrences(T.strict(c["ref"]), names)) for c in data["cases"]) >= T.MIN_NAMES


def test_legacy_baseline_fails_the_gate():
    # The old literal 纠错词库 rewrites 供电局, cloud computing and a colleague's name (ADR-015).
    results = T.score_synthetic(T.load_cases(CASES))
    forced = results["recall"].forced
    assert forced.edits >= T.MIN_EDITS
    assert forced.rate > T.MAX_RATE
    assert results["recall"].fabricated > 0
    assert T.verdict(results, "recall") == T.FAIL


def test_a_perfect_recall_tier_passes_the_gate():
    data = T.load_cases(CASES)
    terms = T.parse_glossary_json(data["glossary"])
    names = T.private_names(terms, data["extraNames"])
    results = {}
    for case in data["cases"]:
        T.score_texts(case["ref"], [("raw", case["asr"]), ("recall", case["ref"])], terms, names, results)
    assert results["recall"].forced.false == 0
    assert results["recall"].fabricated == 0
    assert T.verdict(results, "recall") == T.PASS


def test_cases_file_is_validated(tmp_path):
    glossary = {"format": "wenjian-glossary", "terms": []}
    p = tmp_path / "cases.json"
    for cases, message in (([{"id": "a", "kind": "positive", "asr": "x", "ref": "y"},
                             {"id": "a", "kind": "positive", "asr": "x", "ref": "y"}], "duplicate"),
                           ([], "non-empty"),
                           ([{"kind": "positive", "asr": "x", "ref": "y"}], "string id")):
        p.write_text(json.dumps({"format": "wenjian-term-cases", "glossary": glossary, "cases": cases}),
                     encoding="utf-8")
        with pytest.raises(ValueError, match=message):
            T.load_cases(p)


# MARK: command line


def _write(directory, name, text):
    directory.mkdir(exist_ok=True)
    (directory / name).write_text(text, encoding="utf-8")


def test_score_command_reads_tier_directories(tmp_path, capsys):
    _write(tmp_path / "refs", "m1.txt", "[[柏青岚]]说我们用 Claude 写。")
    _write(tmp_path / "t1", "m1.txt", "柏青岚说我们用 cloud 写。")
    _write(tmp_path / "t3", "m1.md", "# 标题\n\n## 文字稿\n\n**00:00:01** 柏青岚说我们用 Claude 写。\n")
    _write(tmp_path / "sum", "m1.json", json.dumps({"people": ["柏青岚", "戚远山"]}, ensure_ascii=False))
    (tmp_path / "glossary.csv").write_text("标准词,类型,常听错成\nClaude,术语,cloud\n", encoding="utf-8")
    (tmp_path / "names.txt").write_text("柏青岚\n戚远山\n", encoding="utf-8")
    code = T.main(["score", str(tmp_path / "refs"), "--glossary", str(tmp_path / "glossary.csv"),
                   "--names", str(tmp_path / "names.txt"), "--tier", f"raw={tmp_path / 't1'}",
                   "--tier", f"recall={tmp_path / 't3'}", "--summaries", str(tmp_path / "sum"), "--json"])
    assert code == 0
    out = json.loads(capsys.readouterr().out)
    recall = out["tiers"][1]
    assert (recall["tier"], recall["forced"]["edits"], recall["forced"]["false"]) == ("recall", 1, 0)
    assert recall["verdict"] == T.FAIL  # 戚远山 is in the summary but not in the transcript
    assert out["summary_fabricated"] == 1
    assert "examples" not in recall


def test_score_command_errors(tmp_path, capsys):
    _write(tmp_path / "refs", "m1.txt", "x")
    _write(tmp_path / "t1", "other.txt", "x")
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\n", encoding="utf-8")
    assert T.main(["score", str(tmp_path / "refs"), "--glossary", str(tmp_path / "g.csv"),
                   "--tier", f"raw={tmp_path / 't1'}"]) == 2
    assert "no output in tier raw" in capsys.readouterr().err
    assert T.main(["score", str(tmp_path / "refs"), "--glossary", str(tmp_path / "g.csv"),
                   "--tier", f"recall={tmp_path / 't1'}"]) == 2


def test_summary_fabrications_fail_the_gate_and_summaries_must_cover_every_reference(tmp_path, capsys):
    refs, t1, t3, sums = (tmp_path / d for d in ("refs", "t1", "t3", "sums"))
    for i in range(50):
        _write(refs, f"m{i}.txt", "闻舟用 Claude 算 Token。")
        _write(t1, f"m{i}.txt", "闻舟用 cloud 算 Token。")
        _write(t3, f"m{i}.txt", "闻舟用 Claude 算 Token。")
        _write(sums, f"m{i}.json", json.dumps({"people": ["闻舟", "柏青岚"]}, ensure_ascii=False))
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\nClaude,术语,cloud\n闻舟,人名,\n", encoding="utf-8")
    args = ["score", str(refs), "--glossary", str(tmp_path / "g.csv"), "--tier", f"raw={t1}",
            "--tier", f"recall={t3}", "--summaries", str(sums), "--gate"]
    assert T.main(args) == 1
    assert T.FAIL in capsys.readouterr().out
    (sums / "m0.json").unlink()
    assert T.main(args) == 2
    assert "no summary for m0" in capsys.readouterr().err


def test_gate_fails_without_a_gated_tier(tmp_path, capsys):
    _write(tmp_path / "refs", "m1.txt", "x")
    _write(tmp_path / "t1", "m1.txt", "x")
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\n", encoding="utf-8")
    assert T.main(["score", str(tmp_path / "refs"), "--glossary", str(tmp_path / "g.csv"),
                   "--tier", f"raw={tmp_path / 't1'}", "--gate"]) == 1
    assert "missing hotword, recall, ai" in capsys.readouterr().err
    assert T.gate_code({"raw": T.TierResult("raw")}) == 1
    assert "no gate" in capsys.readouterr().err


def test_release_gate_needs_all_four_tiers(tmp_path, capsys):
    dirs = {t: tmp_path / t for t in ("refs", "t1", "t2", "t3", "t4")}
    for i in range(50):
        _write(dirs["refs"], f"m{i}.txt", "[[闻舟]]用 Claude 算 Token。")
        _write(dirs["t1"], f"m{i}.txt", "闻舟用 cloud 算 Token。")
        for t in ("t2", "t3", "t4"):
            _write(dirs[t], f"m{i}.txt", "闻舟用 cloud 算 Token。" if t == "t2" else "闻舟用 Claude 算 Token。")
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\nClaude,术语,cloud\n", encoding="utf-8")
    base = ["score", str(dirs["refs"]), "--glossary", str(tmp_path / "g.csv"), "--gate", "--tier", f"raw={dirs['t1']}"]
    assert T.main([*base, "--tier", f"recall={dirs['t3']}", "--tier", f"ai={dirs['t4']}"]) == 1
    assert "missing hotword" in capsys.readouterr().err
    # All four tiers: forced passes; the ai tier changed nothing, so its rate is 样本不足.
    assert T.main([*base, "--tier", f"hotword={dirs['t2']}", "--tier", f"recall={dirs['t3']}",
                   "--tier", f"ai={dirs['t4']}"]) == 1
    capsys.readouterr()
    assert T.main([*base, "--tier", f"hotword={dirs['t2']}", "--tier", f"recall={dirs['t3']}"]) == 1


def test_synthetic_command_and_gate(capsys):
    assert T.main(["synthetic", str(CASES)]) == 0
    table = capsys.readouterr().out
    assert "| recall |" in table and T.FAIL in table
    assert T.main(["synthetic", str(CASES), "--gate"]) == 1


def test_blank_extra_names_are_rejected(tmp_path):
    p = tmp_path / "cases.json"
    p.write_text(json.dumps({"format": "wenjian-term-cases", "glossary": {"format": "wenjian-glossary", "terms": []},
                             "extraNames": [" "], "cases": [{"id": "a", "kind": "name", "asr": "x", "ref": "y"}]}),
                 encoding="utf-8")
    with pytest.raises(ValueError, match="extraNames"):
        T.load_cases(p)


def test_summary_body_counts_every_place():
    s = T.Summary([], "初雾主持。初雾负责。")
    assert T.summary_fabrications("讨论预算。", s, ["初雾"]) == ["初雾", "初雾"]


def test_summary_people_need_a_marked_name_when_references_are_marked():
    s = T.Summary(["晨光"], "晨光照进办公室。")
    # 晨光 is in the transcript only as the ordinary word: as a person it is made up; the
    # body's 晨光 is the same word the transcript has.
    assert T.summary_fabrications("晨光照进办公室。", s, ["晨光"], marked=[]) == ["晨光"]
    assert T.summary_fabrications("[[晨光]]来了。", T.Summary(["晨光"], ""), ["晨光"], marked=["晨光"]) == []


def test_names_marked_in_one_reference_are_searched_for_in_all(tmp_path, capsys):
    dirs = {t: tmp_path / t for t in ("refs", "t1", "t2", "t3", "t4", "sums")}
    for t in ("refs", "t1", "t2", "t3", "t4"):
        _write(dirs[t], "a.txt", "[[初雾]]主持。" if t == "refs" else "初雾主持。")
        _write(dirs[t], "b.txt", "初雾结束。" if t == "t4" else "会议结束。")
    _write(dirs["sums"], "a.json", json.dumps({"people": ["初雾"]}, ensure_ascii=False))
    _write(dirs["sums"], "b.json", json.dumps({"people": [], "summary": "初雾主持。初雾负责。"}, ensure_ascii=False))
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\n", encoding="utf-8")
    code = T.main(["score", str(dirs["refs"]), "--glossary", str(tmp_path / "g.csv"), "--json",
                   "--summaries", str(dirs["sums"])] + [f"--tier={t}={dirs[d]}" for t, d in
                                                         (("raw", "t1"), ("hotword", "t2"), ("recall", "t3"),
                                                          ("ai", "t4"))])
    assert code == 0
    out = json.loads(capsys.readouterr().out)
    assert out["tiers"][3]["fabricated"] == 1
    assert out["summary_fabricated"] == 2


def test_ordinary_words_a_person_marked_in_a_summary_are_not_names(tmp_path):
    names = ["晨光", "初雾"]
    s = _summary(tmp_path, "o.json", json.dumps({"summary": "晨光照进办公室。初雾主持。"}, ensure_ascii=False))
    assert T.summary_fabrications("早上的阳光照进办公室。", s, names, []) == ["晨光", "初雾"]
    s = _summary(tmp_path, "o.json", json.dumps({"summary": "{{晨光}}照进办公室。初雾主持。"}, ensure_ascii=False))
    assert T.summary_fabrications("早上的阳光照进办公室。", s, names, []) == ["初雾"]
    s = _summary(tmp_path, "o.md", "# t\n\n{{晨光}}照进办公室。\n")
    assert T.summary_fabrications("早上的阳光照进办公室。", s, names, []) == []
    # A mistyped mark hides nothing: the hit is still counted.
    s = _summary(tmp_path, "o.txt", "{{晨光照进办公室。")
    assert T.summary_fabrications("早上的阳光照进办公室。", s, names, []) == ["晨光"]


def test_json_examples_in_a_summary_are_not_marks(tmp_path):
    summary = {"summary": '{{晨光}}照进办公室。配置示例为 {"audio":{"enabled":true}}。'}
    s = _summary(tmp_path, "cfg.json", json.dumps(summary, ensure_ascii=False))
    assert T.summary_fabrications("早上的阳光照进办公室。配置启用音频。", s, ["晨光"], []) == []
    summary = {"summary": '早上的阳光照进办公室。配置示例为 {"audio":{"enabled":true}}。'}
    s = _summary(tmp_path, "cfg2.json", json.dumps(summary, ensure_ascii=False))
    assert T.summary_fabrications("早上的阳光照进办公室。配置启用音频。", s, ["晨光"], []) == []


def test_summary_hits_are_listed_for_a_person_to_check(tmp_path, capsys):
    dirs = {t: tmp_path / t for t in ("refs", "t1", "t2", "t3", "t4", "sums")}
    for t in ("refs", "t1", "t2", "t3", "t4"):
        _write(dirs[t], "a.txt", "[[晨光]]项目按期交付。" if t == "refs" else "晨光项目按期交付。")
        _write(dirs[t], "b.txt", "早上的阳光照进办公室。")
    _write(dirs["sums"], "a.json", "{}")
    _write(dirs["sums"], "b.json", json.dumps({"summary": "晨光照进办公室。"}, ensure_ascii=False))
    (tmp_path / "g.csv").write_text("标准词,类型,常听错成\n", encoding="utf-8")
    args = ["score", str(dirs["refs"]), "--glossary", str(tmp_path / "g.csv"), "--json", "--examples",
            "--summaries", str(dirs["sums"])] + [f"--tier={t}={dirs[d]}" for t, d in
                                                (("raw", "t1"), ("hotword", "t2"), ("recall", "t3"), ("ai", "t4"))]
    T.main(args)
    out = json.loads(capsys.readouterr().out)
    assert (out["summary_fabricated"], out["summary_hits"]) == (1, ["b: 晨光"])
    _write(dirs["sums"], "b.json", json.dumps({"summary": "{{晨光}}照进办公室。"}, ensure_ascii=False))
    T.main(args)
    assert json.loads(capsys.readouterr().out)["summary_fabricated"] == 0
