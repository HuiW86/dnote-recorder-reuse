"""AI summaries through the backend (G1, G2a): the app's prompts (ADR-009), its reply rules, and the
summarize task."""

import importlib.util
import json
import uuid
from dataclasses import dataclass, field
from datetime import UTC, datetime

import pytest
from conftest import BACKEND, bearer
from sqlalchemy import text
from test_recordings import meta, uploaded
from test_transcripts import ScriptedTranscriber, task_of

from revive_api import summaries, tasks, usage
from revive_api.asr import Segment, TranscriptResult
from revive_api.llm import ChatModelError, ChatReply
from revive_api.models import Summary
from revive_api.routers.summaries import SummaryOut
from revive_api.worker import HANDLERS

GOOD = json.dumps(
    {
        "scene": "meeting",
        "title": " 周会排期 ",
        "summary": "下周三上线。",
        "sections": [{"heading": "结论与决定", "items": ["下周三上线", " "]}, {"heading": "分歧与风险", "items": []}],
        "todos": ["老王周二前测完", ""],
        "tags": ["#排期", "上线"],
        "people": ["老王"],
        "outline": [{"title": "排期", "points": ["下周三上线"]}],
    },
    ensure_ascii=False,
)


# MARK: One source of prompts


def _fixture_cases() -> dict[str, str]:
    spec = importlib.util.spec_from_file_location("make_prompt_fixtures", BACKEND / "scripts/make_prompt_fixtures.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.FIXTURES, module.CASES


def test_prompts_match_the_fixtures_the_app_checks():
    folder, cases = _fixture_cases()
    assert sorted(p.name for p in folder.iterdir()) == sorted(cases)
    for name, prompt in cases.items():
        assert (folder / name).read_text(encoding="utf-8") == prompt, name


def test_prompts_keep_the_rules():
    open_prompt = summaries.system_prompt(None)
    for rule in ("只写录音里真有的内容", "听不清的不要猜", "全部用简体中文", "先判断场景"):
        assert rule in open_prompt
    for scene in summaries.SCENES:
        assert f"- {scene.code}（{scene.name}）" in open_prompt
    assert "场景已经确定是 sales" in summaries.system_prompt("sales")
    assert summaries.system_prompt(None, "  ") == open_prompt
    long_job = summaries.system_prompt(None, "长" * 60)
    assert "「" + "长" * 40 + "」" in long_job and "长" * 41 not in long_job


def test_detail_follows_the_setting_or_the_length():
    """纪要详略 (SummaryDetailLevel.depth): auto by minutes, a text file by its characters."""
    minute = 60_000
    assert [summaries.depth("auto", m * minute, 99_999) for m in (14, 15, 44, 45, 110)] == [
        "concise",
        "standard",
        "standard",
        "detailed",
        "detailed",
    ]
    assert [summaries.depth("auto", 0, c) for c in (2_999, 3_000, 9_000)] == ["concise", "standard", "detailed"]
    assert summaries.depth("concise", 110 * minute, 25_000) == "concise"
    assert summaries.depth("detailed", minute, 10) == "detailed"


def test_the_prompt_asks_for_the_depth():
    concise = summaries.system_prompt(None, depth="concise")
    standard = summaries.system_prompt(None)
    detailed = summaries.system_prompt(None, depth="detailed")
    assert "详略要求（精简）" in concise and "summary 两到四句话" in concise
    assert "详略要求（标准）" in standard and "两到四句话" not in standard
    assert "详略要求（详尽）" in detailed and "两到四句话" not in detailed
    for rule in ("不要过度压缩", "各方观点和理由", "每条可以写二到四句", "不要省略议题"):
        assert rule in detailed
    assert all("quotes 最多 8 句" in p for p in (concise, standard, detailed))
    assert "不要过度压缩" in summaries.chunk_prompt(1) and "每条一行" not in summaries.chunk_prompt(1)
    # A new title still reads at most 9000 characters, though summaries now take more in one go.
    assert summaries.retitle_message("字" * 30_000, "t").count("字") == summaries.RETITLE_MATERIAL_LIMIT


def test_long_summaries_are_split_by_topic():
    """The app's longSummariesAreSplitByTopic."""
    concise = summaries.system_prompt("meeting", depth="concise")
    assert "- sections 使用所选场景的栏目名" in concise
    assert "分章：" not in concise and "outline 给空数组" not in concise
    for depth in ("standard", "detailed"):
        prompt = summaries.system_prompt("meeting", depth=depth)
        assert "分章：场景是 meeting、talk、interview、conference、lesson、sales 时，sections 不用场景栏目名" in prompt
        assert "不要按「结论 / 讨论 / 风险」拆散" in prompt
        assert "场景是其他代号时，sections 使用所选场景的栏目名" in prompt
        assert "outline 给空数组 []" in prompt and "sections 必须使用所选场景的栏目名" not in prompt
    assert set(summaries.TOPIC_CHAPTER_SCENES) <= set(summaries.BY_CODE)


def test_the_prompt_asks_for_written_prose_and_structured_todos():
    for depth in ("concise", "standard", "detailed"):
        prompt = summaries.system_prompt(None, depth=depth)
        assert "「**核心概念**：完整阐述」" in prompt
        assert "去掉口语填充词" in prompt and "「对方提到……」" in prompt
        assert '"todos": ["事项 — 责任方或涉及方：目标与说明' in prompt
        assert prompt.endswith("书面：**价格与账期**：对方接受现有报价，但希望账期延长至 90 天。")
    lawyer = summaries.system_prompt(None, "律师")
    assert "找到出处（可以改写成书面语，意思不能变）" in lawyer and "对应的原话" not in lawyer


def test_bold_leads_and_structured_todos_are_kept_as_written():
    reply = json.dumps(
        {
            "scene": "meeting",
            "summary": "S",
            "sections": [{"heading": "市场定位与商业合作模式", "items": ["**渠道节奏**：先在华东跑通。"]}],
            "todos": ["整理试点名单 — 市场部：周一前提交"],
            "outline": [],
        },
        ensure_ascii=False,
    )
    draft = summaries.parse(reply, None)
    assert draft.sections == [{"heading": "市场定位与商业合作模式", "items": ["**渠道节奏**：先在华东跑通。"]}]
    assert draft.todos == ["整理试点名单 — 市场部：周一前提交"] and draft.outline == []


# MARK: Reading replies (the app's SummaryParsingTests)


def test_reads_a_good_reply():
    draft = summaries.parse(GOOD, None)
    assert (draft.scene, draft.title, draft.summary) == ("meeting", "周会排期", "下周三上线。")
    assert draft.sections == [{"heading": "结论与决定", "items": ["下周三上线"]}]
    assert (draft.todos, draft.tags, draft.people) == (["老王周二前测完"], ["排期", "上线"], ["老王"])


def test_legacy_summary_response_keeps_existing_content():
    content = summaries.parse(GOOD, None).content()
    del content["outline"], content["quotes"]
    row = Summary(
        id=uuid.uuid4(),
        recording_id=uuid.uuid4(),
        scene="meeting",
        content=content,
        model="legacy",
        created_at=datetime(2026, 1, 1, tzinfo=UTC),
    )
    result = SummaryOut.of(row)
    assert result.outline == [] and result.quotes == []
    assert result.summary == "下周三上线。" and result.sections[0].items == ["下周三上线"]


NESTED = json.dumps(
    {
        "scene": "meeting",
        "summary": "S",
        "sections": [
            {
                "heading": "讨论要点",
                "items": [],
                "subsections": [
                    {
                        "heading": " 排期 ",
                        "items": ["周三上线"],
                        "subsections": [
                            {
                                "heading": "灰度",
                                "items": ["先放三天"],
                                "subsections": [{"heading": "范围", "items": ["内测"]}],
                            }
                        ],
                    },
                    {"heading": "空的", "items": [" "]},
                    "not a section",
                ],
            },
            {"heading": "空栏", "items": [], "subsections": [{"heading": "也空", "items": []}]},
        ],
    },
    ensure_ascii=False,
)


def test_reads_subsections_up_to_three_levels():
    # The same reply as the app's SummaryParsingTests.readsSubsectionsUpToThreeLevels.
    draft = summaries.parse(NESTED, None)
    assert draft.sections == [
        {
            "heading": "讨论要点",
            "items": [],
            "subsections": [
                {
                    "heading": "排期",
                    "items": ["周三上线"],
                    "subsections": [{"heading": "灰度", "items": ["先放三天", "范围：内测"]}],
                }
            ],
        }
    ]


def test_runaway_nesting_stops():
    section = {"heading": "底", "items": ["x"]}
    for n in range(40):
        section = {"heading": f"层{n}", "items": [], "subsections": [section]}
    assert summaries.parse(json.dumps({"summary": "S", "sections": [section]}), None).sections == []
    four = {"heading": "四", "items": ["d"]}
    shallow = {"heading": "一", "items": [], "subsections": [{"heading": "二", "items": [], "subsections": [
        {"heading": "三", "items": [], "subsections": [four]}]}]}  # fmt: skip
    got = summaries.parse(json.dumps({"summary": "S", "sections": [shallow]}, ensure_ascii=False), None).sections
    assert got[0]["subsections"][0]["subsections"][0]["items"] == ["四：d"]


def test_nested_sections_go_out_and_old_rows_read_flat():
    content = summaries.parse(NESTED, None).content()
    row = Summary(
        id=uuid.uuid4(),
        recording_id=uuid.uuid4(),
        scene="meeting",
        content=content,
        model="m",
        created_at=datetime(2026, 1, 1, tzinfo=UTC),
    )
    out = SummaryOut.of(row).model_dump()
    assert out["sections"][0]["subsections"][0]["subsections"][0] == {
        "heading": "灰度",
        "items": ["先放三天", "范围：内测"],
        "subsections": [],
    }
    content["sections"] = [{"heading": "结论与决定", "items": ["下周三上线"]}]  # stored before sub-topics
    assert SummaryOut.of(row).sections[0].subsections == []


def test_reads_json_wrapped_in_prose_and_thinking():
    reply = f'<think>这是会议吗？{{"scene":"call"}}</think>好的，整理如下：\n```json\n{GOOD}\n```\n希望有帮助。'
    draft = summaries.parse(reply, None)
    assert draft.scene == "meeting" and draft.summary == "下周三上线。"


def test_reads_outline_and_quotes_capped():
    points = [f"点{i}" for i in range(1, 16)]
    reply = json.dumps(
        {
            "summary": "s",
            "outline": [{"title": f"话题{i}", "points": points} for i in range(1, 26)] + [{"title": " "}],
            "quotes": [f"「原话{i}」" for i in range(1, 11)],
        },
        ensure_ascii=False,
    )
    draft = summaries.parse(reply, None)
    assert [o["title"] for o in draft.outline] == [f"话题{i}" for i in range(1, 21)]
    assert all(o["points"] == points[:12] for o in draft.outline)
    assert draft.quotes == [f"原话{i}" for i in range(1, 9)]
    long_topic = json.dumps({"summary": "s", "outline": [{"title": "题" * 70}]}, ensure_ascii=False)
    assert summaries.parse(long_topic, None).outline[0]["title"] == "题" * 60
    assert summaries.parse('{"summary": "s"}', None).outline == []


def test_a_reply_without_a_summary_is_bad():
    for reply in ('{"scene": "meeting", "title": "t"}', '{"summary": "   "}', "没有 JSON", "} 反了 {", "[1, 2]"):
        with pytest.raises(summaries.BadReply):
            summaries.parse(reply, None)


def test_the_scene_is_read_tolerantly():
    assert summaries.parse('{"scene": "podcast", "summary": "s"}', None).scene == "other"
    assert summaries.parse('{"summary": "s"}', None).scene == "other"
    assert summaries.parse('{"scene": " Sales ", "summary": "s"}', None).scene == "sales"
    assert summaries.parse('{"scene": "课程", "summary": "s"}', None).scene == "lesson"
    assert summaries.parse('{"scene": "sales", "summary": "s"}', "call").scene == "call"


def test_caps_title_tags_and_people():
    reply = json.dumps(
        {
            "summary": "s",
            "title": "长" * 40,
            "tags": [f"#标签{i}" for i in range(1, 11)] + ["#"],
            "people": [f"人{i}" for i in range(1, 31)],
        },
        ensure_ascii=False,
    )
    draft = summaries.parse(reply, None)
    assert len(draft.title) == 30
    assert draft.tags == [f"标签{i}" for i in range(1, 9)]
    assert draft.people == [f"人{i}" for i in range(1, 25)]


def test_split_matches_the_app():
    text_ = "字" * 35 + "。" + "字" * 20
    pieces = summaries.split(text_, 40)
    assert [len(p) for p in pieces] == [36, 20] and pieces[0].endswith("。")
    assert [len(p) for p in summaries.split("字" * 100, 40)] == [40, 40, 20]
    assert summaries.split("一句话。", 6000) == ["一句话。"]
    assert summaries.split("", 6000) == []


def test_durations_read_like_speech():
    assert [summaries.prompt_duration(ms) for ms in (45_000, 125_000, 3_600_000, 3_900_000)] == [
        "45 秒",
        "2 分钟",
        "1 小时",
        "1 小时 5 分",
    ]


# MARK: The summarize task


@dataclass
class ScriptedModel:
    name: str = "scripted"
    replies: list = field(default_factory=lambda: [GOOD])
    calls: list[dict] = field(default_factory=list)

    async def complete(self, system: str, user: str, json_reply: bool) -> ChatReply:
        self.calls.append({"system": system, "user": user, "json": json_reply})
        reply = self.replies.pop(0) if len(self.replies) > 1 else self.replies[0]
        if isinstance(reply, Exception):
            raise reply
        return ChatReply(reply, "scripted-model-1", 100, 20)


@pytest.fixture
def model(h) -> ScriptedModel:
    h.run.chat = ScriptedModel()
    return h.run.chat


async def transcribed(h, tokens, lines: list[str] | None = None) -> dict:
    asr = ScriptedTranscriber()
    if lines is not None:
        asr.result = TranscriptResult("zh", [Segment(i * 1000, i * 1000 + 900, t) for i, t in enumerate(lines)], 1, "s")
    h.run.transcriber = asr
    recording = await uploaded(h, tokens)
    await h.http.post(f"/v1/recordings/{recording['id']}/transcribe", headers=bearer(tokens))
    assert await tasks.run_one(h.run, HANDLERS)
    return recording


async def test_summarize_end_to_end(h, model):
    tokens = await h.sms_login()
    recording = await transcribed(h, tokens)
    path = f"/v1/recordings/{recording['id']}/summaries"
    assert (await h.http.get(path, headers=bearer(tokens))).json() == []
    queued = await h.http.post(
        path, headers=bearer(tokens), json={"template_id": "meeting", "profession": " 产品经理 "}
    )
    assert queued.status_code == 202 and queued.json()["kind"] == "summarize"
    assert await tasks.run_one(h.run, HANDLERS)
    assert (await task_of(h, tokens, queued.json()["id"]))["status"] == "succeeded"

    # One request, with the app's prompt for the picked scene and job, and the app's user message.
    # 纪要详略 defaults to auto: a one-minute recording gets the concise prompt.
    assert len(model.calls) == 1 and model.calls[0]["json"] is True
    assert model.calls[0]["system"] == summaries.system_prompt("meeting", "产品经理", "concise")
    assert model.calls[0]["user"] == "录音时长：1 分钟\n\n文字稿：\n大家好，开始开会。\n先说回款。\n好的。"

    listed = (await h.http.get(path, headers=bearer(tokens))).json()
    assert len(listed) == 1
    got = listed[0]
    assert got["outline"] == [{"title": "排期", "points": ["下周三上线"]}]
    assert (got["scene"], got["title"], got["summary"], got["model"]) == (
        "meeting",
        "周会排期",
        "下周三上线。",
        "scripted-model-1",
    )
    assert got["sections"] == [{"heading": "结论与决定", "items": ["下周三上线"], "subsections": []}]
    assert got["tags"] == ["排期", "上线"]
    async with h.run.engine.connect() as connection:
        usage = (await connection.execute(text("SELECT kind, amount FROM usage_records ORDER BY kind"))).all()
    assert [tuple(u) for u in usage] == [("asr_seconds", 62), ("llm_tokens", 120)]

    # Regenerating keeps the earlier one; the newest comes first.
    model.replies = [GOOD.replace("周会排期", "第二版").replace("下周三上线", "周四发布")]
    h.clock.advance(seconds=1)
    await h.http.post(path, headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    versions = (await h.http.get(path, headers=bearer(tokens))).json()
    assert [(s["title"], s["summary"], s["outline"][0]["points"]) for s in versions] == [
        ("第二版", "周四发布。", ["周四发布"]),
        ("周会排期", "下周三上线。", ["下周三上线"]),
    ]
    # No template: the model chooses.
    assert model.calls[1]["system"] == summaries.system_prompt(None, depth="concise")

    # 纪要详略 picked in the app wins over the length.
    h.clock.advance(seconds=1)
    await h.http.post(path, headers=bearer(tokens), json={"detail_level": "detailed"})
    await tasks.run_one(h.run, HANDLERS)
    assert model.calls[2]["system"] == summaries.system_prompt(None, depth="detailed")


async def test_a_two_hour_transcript_is_one_request(h, model):
    """About 25 000 characters (1 h 50 min of talk) go in one request: no compression round."""
    tokens = await h.sms_login()
    lines = ["这一句有十个字左右。" * 50] * 50
    recording = await transcribed(h, tokens, lines)
    await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    assert len(model.calls) == 1 and model.calls[0]["user"].endswith(summaries.material([{"text": t} for t in lines]))


async def test_a_long_transcript_is_compressed_chunk_by_chunk_first(h, model):
    tokens = await h.sms_login()
    lines = ["这一句有十个字左右。" * 50] * 58  # about 29 000 characters
    recording = await transcribed(h, tokens, lines)
    material = summaries.material([{"text": t} for t in lines])
    assert len(material) > summaries.LONG_TRANSCRIPT_THRESHOLD
    chunks = summaries.split(material, summaries.CHUNK_SIZE)
    assert len(chunks) == 2
    model.replies = ["第一段笔记", "第二段笔记", GOOD]
    await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    assert [(c["system"], c["user"], c["json"]) for c in model.calls[:2]] == [
        (summaries.chunk_prompt(1), chunks[0], False),
        (summaries.chunk_prompt(2), chunks[1], False),
    ]
    assert model.calls[2]["user"].endswith("文字稿：\n" + summaries.chunk_notes(["第一段笔记", "第二段笔记"]))
    async with h.run.engine.connect() as connection:
        assert (
            await connection.execute(text("SELECT amount FROM usage_records WHERE kind = 'llm_tokens'"))
        ).scalar() == 360


async def test_summarize_needs_a_transcript_and_is_not_queued_twice(h, model):
    tokens = await h.sms_login()
    bare = await uploaded(h, tokens, b"no transcript yet")
    early = await h.http.post(f"/v1/recordings/{bare['id']}/summaries", headers=bearer(tokens))
    assert early.status_code == 409 and early.json()["error"]["code"] == "no_transcript"
    recording = await transcribed(h, tokens)
    path = f"/v1/recordings/{recording['id']}/summaries"
    unknown = await h.http.post(path, headers=bearer(tokens), json={"template_id": "podcast"})
    assert unknown.status_code == 422 and unknown.json()["error"]["code"] == "unknown_template"
    level = await h.http.post(path, headers=bearer(tokens), json={"detail_level": "verbose"})
    assert level.status_code == 422 and level.json()["error"]["code"] == "unknown_detail_level"
    first = await h.http.post(path, headers=bearer(tokens))
    again = await h.http.post(path, headers=bearer(tokens), json={"template_id": "call"})
    assert again.status_code == 200 and again.json()["id"] == first.json()["id"]
    other = await h.sms_login("13900000000")
    assert (await h.http.post(path, headers=bearer(other))).status_code == 404
    assert (await h.http.get(path, headers=bearer(other))).status_code == 404


async def test_an_unreadable_reply_is_retried_and_a_dead_model_fails(h, model):
    tokens = await h.sms_login()
    recording = await transcribed(h, tokens)
    model.replies = ["抱歉，我不能输出 JSON。", GOOD]
    task_id = (await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))).json()["id"]
    await tasks.run_one(h.run, HANDLERS)
    state = await task_of(h, tokens, task_id)
    assert state["status"] == "queued" and state["error"]["code"] == "bad_reply"
    h.clock.advance(seconds=30)
    await tasks.run_one(h.run, HANDLERS)
    tokens = await h.sms_login()
    assert (await task_of(h, tokens, task_id))["status"] == "succeeded"
    # The unreadable attempt cost tokens too: kept, but not counted against the allowance.
    async with h.run.engine.connect() as connection:
        rows = (
            await connection.execute(
                text("SELECT kind, sum(amount) FROM usage_records WHERE kind LIKE 'llm%' GROUP BY kind ORDER BY kind")
            )
        ).all()
    assert [tuple(r) for r in rows] == [("llm_tokens", 120), ("llm_unbilled", 120)]
    assert (await h.http.get("/v1/me/usage", headers=bearer(tokens))).json()["llm_tokens"]["used"] == 120

    model.replies = [ChatModelError("llm_refused", "内容不合规，模型拒绝回答", retryable=False)]
    task_id = (await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))).json()["id"]
    await tasks.run_one(h.run, HANDLERS)
    state = await task_of(h, tokens, task_id)
    assert state["status"] == "failed" and state["error"]["code"] == "llm_refused"


async def test_templates_are_the_scenes(h):
    tokens = await h.sms_login()
    listed = (await h.http.get("/v1/templates", headers=bearer(tokens))).json()
    assert [t["id"] for t in listed] == [s.code for s in summaries.SCENES]
    assert listed[0] == {
        "id": "meeting",
        "name": "会议",
        "definition": "多人围绕议题讨论并形成决定的内部会议、例会、评审",
        "headings": ["结论与决定", "讨论要点", "分歧与风险"],
        "is_builtin": True,
    }
    assert (await h.http.get("/v1/templates")).status_code == 401


async def test_the_stand_in_model_runs_the_whole_pipeline(h):
    tokens = await h.sms_login()
    recording = await uploaded(h, tokens)
    await h.http.post(f"/v1/recordings/{recording['id']}/transcribe", headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    listed = (await h.http.get(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))).json()
    assert listed[0]["model"] == "stand-in" and "替身" in listed[0]["summary"]


async def test_deleting_the_account_deletes_summaries_and_keeps_usage(h, model):
    tokens = await h.sms_login()
    recording = await transcribed(h, tokens)
    await h.http.post(f"/v1/recordings/{recording['id']}/summaries", headers=bearer(tokens))
    await tasks.run_one(h.run, HANDLERS)
    assert await h.count("summaries") == 1
    await h.http.delete("/v1/me", headers=bearer(tokens))
    assert await h.count("summaries") == 0 and await h.count("usage_records") == 2


async def test_a_summary_from_the_apps_own_transcript(h, model):
    """No audio on the server: the app's transcript is enough to summarize (product-spec.md §7.3b)."""
    tokens = await h.sms_login()
    bare = (await h.http.post("/v1/recordings", headers=bearer(tokens), json=meta(None))).json()
    lines = [
        {"start_ms": 0, "end_ms": 1500, "text": "大家好，开始开会。"},
        {"start_ms": 1500, "end_ms": 4000, "text": "先说回款。"},
    ]
    path = f"/v1/recordings/{bare['id']}/transcript"
    put = await h.http.put(path, headers=bearer(tokens), json={"engine": "on-device", "segments": lines})
    assert put.status_code == 200
    queued = await h.http.post(f"/v1/recordings/{bare['id']}/summaries", headers=bearer(tokens), json={})
    assert queued.status_code == 202, queued.text
    assert await tasks.run_one(h.run, HANDLERS)
    assert "大家好，开始开会。\n先说回款。" in model.calls[0]["user"]


async def test_unbilled_tokens_are_kept_after_the_account_is_gone(h):
    # The account was deleted while the model ran: the cost stays, without a user.
    tokens = await h.sms_login()
    me = (await h.http.get("/v1/me", headers=bearer(tokens))).json()
    await usage.record_unbilled(h.run, uuid.UUID(me["id"]), 30)
    await usage.record_unbilled(h.run, uuid.uuid4(), 50)
    async with h.run.engine.connect() as connection:
        rows = (
            await connection.execute(
                text("SELECT user_id::text, amount FROM usage_records WHERE kind = 'llm_unbilled' ORDER BY amount")
            )
        ).all()
    assert [tuple(r) for r in rows] == [(me["id"], 30), (None, 50)]
