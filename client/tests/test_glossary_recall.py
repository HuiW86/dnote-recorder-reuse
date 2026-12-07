"""glossary_recall: the Python twin of Swift's Glossary.Recall (test-spec.md T-M2-54). The
Swift tests read the fixture this module writes, so both sides find the same candidates."""

import difflib
import json

import glossary_recall as G


def test_the_swift_fixture_is_up_to_date():
    assert G.main(["fixtures", "--check"]) == 0


def test_the_shared_table_covers_gb2312():
    table = G.readings()
    assert len(table) == 6763
    assert sorted(table["行"]) == ["hang", "heng", "xing"]
    assert sorted(table["绿"]) == ["lu", "lv"]


def test_costs():
    assert G.fuzzy("zhang") == "zan" and G.fuzzy("ning") == "lin" and G.fuzzy("ng") == "ng"
    assert G.syllable_cost("xing", "xin") == 1  # ing/in
    assert G.syllable_cost("jiu", "ju") == 2  # one letter
    assert G.syllable_cost("jiu", "he") == 3
    assert G.char_cost("聚", "具") == 0  # homophones


def found(line, terms):
    return [(c.original, c.canonical, c.reason) for c in G.recall(line, terms)]


def test_homophones_fuzzy_sounds_and_near_spellings():
    terms = [G.Term("聚合平台"), G.Term("陶星野"), G.Term("Token")]
    assert found("具和平台找陶新也算 taken 和 token", terms) == [
        ("具和平台", "聚合平台", "pinyin"), ("陶新也", "陶星野", "pinyin"),
        ("taken", "Token", "spelling"), ("token", "Token", "letterCase")]
    assert found("聚合平台找陶星野算 Token", terms) == []


def test_aliases_hints_and_boundaries():
    claude = G.Term("Claude", ("cloud",))
    assert [c.start for c in G.recall("cloudy，用cloud写", [claude]) if c.reason == "alias"] == [8]
    assert G.recall("就和平台", [G.Term("聚合平台", ("就和平台",), asr_hint=False)]) == []
    assert [c.start for c in G.recall("👍🏽 token", [G.Term("Token")])] == [3]


def _in_reference_over(reference, term, j1, j2):
    """Whether `term` occurs in the reference over the span j1..j2 (a point when empty)."""
    start = reference.find(term)
    while start != -1:
        if start <= j1 and j2 <= start + len(term):
            return True
        start = reference.find(term, start + 1)
    return False


def test_every_misrecognised_synthetic_case_has_a_candidate_where_it_is_wrong():
    data = json.loads(G.CASES.read_text(encoding="utf-8"))
    terms = G.fixture_terms(data)
    wrong = [c for c in data["cases"] if c["asr"] != c["ref"]]
    assert len(wrong) >= 50
    missed = []
    for case in wrong:
        opcodes = difflib.SequenceMatcher(None, case["asr"], case["ref"], autojunk=False).get_opcodes()
        candidates = G.recall(case["asr"], terms)
        # Every place that differs from the reference is covered by a candidate that proposes the
        # term the reference has there.
        for tag, i1, i2, j1, j2 in opcodes:
            if tag != "equal" and not any(c.start <= i1 and i2 <= c.start + c.length
                                          and _in_reference_over(case["ref"], c.canonical, j1, j2) for c in candidates):
                missed.append((case["id"], case["asr"][i1:i2], case["ref"][j1:j2]))
    assert missed == []


def test_recall_changes_nothing_and_ordinary_words_may_be_candidates():
    # 供电 in 供电局 is a candidate: the AI or a person decides in context (ADR-015 items 3, 8).
    supply = G.Term("供应链", ("供电",))
    assert found("明天要去供电局办开户。", [supply]) == [("供电", "供应链", "alias")]
