"""Quick-action runs over the Qt-free transport, against the loopback fake Ollama."""
import json
import queue

import pytest

from ai_desktop import config
from ai_desktop.core.runs import RunService
from ai_desktop.llm.sync_stream import SyncChatTransport  # noqa: F401  (import must not need Qt)
from ai_desktop.llm.thinking import ThinkingCapability
from tests.fake_ollama import FakeOllama


def _frame(content="", done=False, **extra):
    return {"message": {"role": "assistant", "content": content}, "done": done, **extra}


@pytest.fixture
def service(tmp_db, monkeypatch):
    fake = FakeOllama()
    monkeypatch.setattr(config, "OLLAMA_BASE_URL", fake.url)
    monkeypatch.setattr("ai_desktop.core.runs.thinking_capability", lambda model: ThinkingCapability())
    events: queue.Queue = queue.Queue()
    svc = RunService(lambda name, data: events.put((name, data)))
    yield svc, fake, events
    fake.close()


def _until_finished(events, timeout=10):
    deltas = []
    while True:
        name, data = events.get(timeout=timeout)
        if name == "run.finished":
            return deltas, data
        deltas.append(data)


def test_translate_streams_deltas_then_finishes(service):
    svc, fake, events = service
    material = "opencode go 有补全专用的API接口吗"
    translated = [
        "**译文**\nDoes opencode go have a dedicated API for code completion?",
        "\n\n**理解与用法**\n`Does ... have ...?` 用来询问某个事物是否具备某项功能。",
    ]
    fake.enqueue(*(_frame(part) for part in translated), _frame("", done=True, done_reason="stop"))
    started = svc.start({"action_id": "translate", "material": material})
    deltas, finished = _until_finished(events)
    assert [d["text"] for d in deltas if d["kind"] == "content"] == translated
    assert all(d["run_id"] == started["run_id"] for d in deltas)
    assert finished["status"] == "succeeded" and finished["text"] == "".join(translated)
    sent = fake.requests[0]["payload"]
    system, user = sent["messages"]
    assert system["role"] == "system"
    assert "中文原文译成英文" in system["content"]
    assert "把疑问句译成疑问句" in system["content"]
    assert "不要回答原文中的问题" in system["content"]
    assert "原样保留明确的产品名" in system["content"]
    assert "如果原文有明显错误" not in system["content"]
    assert user == {"role": "user", "content": material}
    assert "tools" not in sent


def test_translate_requests_usage_and_examples_for_capitalized_common_words(service):
    svc, fake, events = service
    text = (
        "**译文**\n句子\n\n**理解与用法**\n"
        "在语法中，sentence 指表达完整意思的句子。\n"
        "This sentence has two clauses.（这个句子有两个分句。）"
    )
    fake.enqueue(_frame(text, done=True, done_reason="stop"))

    svc.start({"action_id": "translate", "material": "Sentence"})
    _, finished = _until_finished(events)

    assert finished["status"] == "succeeded" and finished["text"] == text
    system, user = fake.requests[0]["payload"]["messages"]
    assert "普通词即使首字母大写，也按词义翻译" in system["content"]
    assert "理解与用法" in system["content"]
    assert "自然例句及中文译文" in system["content"]
    assert "本次目标语言为简体中文" in system["content"]
    assert "Sentence" not in system["content"]
    assert user == {"role": "user", "content": "Sentence"}


def test_translate_requests_explicit_feedback_on_likely_truncation(service):
    svc, fake, events = service
    material = "Any suggestion about next ste"
    text = (
        "**译文**\n对下一步有什么建议吗？\n\n"
        "**原文问题**\n末尾的 `ste` 可能没写完，按语境应为 `step`。\n\n"
        "**理解与用法**\n更自然的说法是 *Any suggestions for the next step?*"
    )
    fake.enqueue(_frame(text, done=True, done_reason="stop"))

    svc.start({"action_id": "translate", "material": material})
    _, finished = _until_finished(events)

    assert finished["status"] == "succeeded" and finished["text"] == text
    system, user = fake.requests[0]["payload"]["messages"]
    assert "拼写、漏词、语法错误和未写完的词" in system["content"]
    assert "原文没有明显问题时省略「原文问题」" in system["content"]
    assert material not in system["content"]
    assert user == {"role": "user", "content": material}


def test_cancel_stops_a_held_stream(service):
    svc, fake, events = service
    scenario = fake.enqueue(_frame("partial"), hold_open=True)
    started = svc.start({"action_id": "explain", "material": "x"})
    name, data = events.get(timeout=10)
    assert (name, data["text"]) == ("run.delta", "partial")
    assert svc.cancel({"run_id": started["run_id"]}) == {"cancelled": True}
    _, finished = _until_finished(events)
    assert finished["status"] == "cancelled"
    assert scenario.disconnected.wait(5)


def test_unreachable_ollama_reports_connection_error(service, monkeypatch):
    svc, _fake, events = service
    monkeypatch.setattr(config, "OLLAMA_BASE_URL", "http://127.0.0.1:9")
    svc.start({"action_id": "summarize", "material": "x"})
    _, finished = _until_finished(events)
    assert finished["status"] == "failed" and finished["error_code"] == "connection"


def test_http_error_is_reported(service):
    svc, fake, events = service
    fake.enqueue(status=500, chunks=[json.dumps({"error": "boom"}).encode()])
    svc.start({"action_id": "rewrite", "material": "x"})
    _, finished = _until_finished(events)
    assert finished["status"] == "failed" and finished["error_code"] == "http"


def test_unknown_action_and_empty_material_are_rejected(service):
    from ai_desktop.core.protocol import ProtocolError

    svc, _fake, _events = service
    for params in ({"action_id": "nope", "material": "x"}, {"action_id": "translate", "material": "  "}):
        with pytest.raises(ProtocolError):
            svc.start(params)
    assert {a["id"] for a in svc.list_actions({})["actions"]} >= {"translate", "explain"}
