#!/usr/bin/env python3
"""Unit checks for scripts/distill.py that need no database or model. CI runs them on the
oldest Python the Mac jobs use (the system python3, 3.9)."""
import importlib.util
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("distill", os.path.join(ROOT, "scripts", "distill.py"))
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

# Postgres drops trailing zeros in fractions; Python 3.9 fromisoformat does not accept that.
for v in ("2026-09-27T09:03:06.92+00:00", "2026-11-09T12:56:23.746803+00:00", "2026-11-09 16:18:30+00",
          "2026-11-09T16:18:30Z", "2026-11-09T16:18:30.1+03:00"):
    assert d.ts(v).tzinfo is not None, v
assert d.ts("2026-09-27T09:03:06.92+00:00") < d.ts("2026-09-27T09:03:06.921+00:00")

catalog = {"work": {"agentic-platform": {"agentic-platform", "agent-platform"}},
           "personal": {"sud": {"sud", "суд"}}, "travel": {}}
assert d.project_of("agent_platform", catalog) == ("work", "agentic-platform")
assert d.project_of("Суд", catalog) == ("personal", "sud")
assert d.project_of("nothing", catalog) is None

msgs = [{"id": "a", "role": "user", "event_at": "2026-11-01T10:00:00.5+00:00", "content": "Старое " * 100},
        {"id": "b", "role": "user", "event_at": "2026-11-01T10:01:00+00:00", "content": "/tomemo"},
        {"id": "c", "role": "user", "event_at": "2026-11-01T10:02:00+00:00", "content": "Новое решение " * 50},
        {"id": "e", "role": "assistant", "event_at": "2026-11-01T10:03:00.12+00:00", "content": "Принято " * 50}]
tail, size, user = d.build_input({"messages": msgs, "saved_titles": ["Старая записка"]},
                                 {"source": "claude-code", "project_hint": "agent_platform"}, catalog, 200000)
assert [m["id"] for m in tail] == ["c", "e"] and "Старое" not in user and "[1] user: Новое" in user, user[:300]
assert "project agentic-platform in space work" in user and "- Старая записка" in user
assert max(d.ts(m["event_at"]) for m in tail) == d.ts("2026-11-01T10:03:00.12+00:00")

good = {"title": "Решение", "space": "work", "project": None, "body_md": "x", "decisions": ["a, потому что b"],
        "sources": [1, 2, 9], "confidence": 0.8}
mine = {"title": "Личное", "space": "personal", "body_md": "", "decisions": [], "sources": [2], "confidence": 0.9}
cands, dropped = d.to_candidates([good, dict(good, title="Слабое", confidence=0.3), mine], tail, catalog, "agent_platform")
assert dropped == 1 and len(cands) == 2, (dropped, cands)
assert cands[0]["payload"]["project"] == "agentic-platform" and cands[0]["capture_ids"] == ["c", "e"]
assert "project" not in cands[1]["payload"]  # another space keeps no project
cands, dropped = d.to_candidates([dict(good, space="nope"), dict(good, sources=[]), dict(good, title=" ")],
                                 tail, catalog, None)
assert dropped == 3 and not cands, cands
# Related notes: the query is the first user message after the last save; the titles reach the prompt.
assert d.pool_query(tail).startswith("Новое решение") and len(d.pool_query(tail)) <= d.POOL_QUERY_CHARS
assert d.pool_query([{"role": "assistant", "content": "x"}]) is None
_, _, user2 = d.build_input({"messages": msgs, "saved_titles": []},
                            {"source": "claude-code", "project_hint": "agent_platform"}, catalog, 200000,
                            ["Решение по базе (2026-11-01)"])
assert "on related topics:\n- Решение по базе (2026-11-01)" in user2, user2[:600]
assert "on related topics:\nnone" in user

# Model errors: claude -p reports subtype "success" with is_error; the reason is in result.
import json as _json
import subprocess as _sp


class _Done:
    def __init__(self, out):
        self.stdout, self.stderr = _json.dumps(out), ""


def _fake(out):
    return lambda *a, **k: _Done(out)


_real = _sp.run
try:
    _sp.run = _fake({"is_error": True, "subtype": "success",
                     "result": "Failed to authenticate: this login reached its time limit"})
    try:
        d.ask_claude("sonnet", "s", "u")
        raise AssertionError("no error")
    except d.ModelUnavailable as e:
        assert "time limit" in str(e), e
    _sp.run = _fake({"is_error": True, "subtype": "success", "result": "Prompt is too long"})
    try:
        d.ask_claude("sonnet", "s", "u")
        raise AssertionError("no error")
    except d.ModelUnavailable:
        raise AssertionError("not an auth error")
    except RuntimeError as e:
        assert "Prompt is too long" in str(e), e
    _sp.run = _fake({"is_error": False, "structured_output": {"notes": [{"title": "t"}]}, "total_cost_usd": 0.1})
    assert d.ask_claude("sonnet", "s", "u") == ([{"title": "t"}], 0.1)
finally:
    _sp.run = _real
# Token file for unattended runs: used when the env has none, refused when others can read it.
import tempfile as _tf
_home = _tf.mkdtemp()
_old_home, d.HOME = d.HOME, _home
_saved_env = os.environ.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
try:
    assert "CLAUDE_CODE_OAUTH_TOKEN" not in d.claude_env()
    _tok = os.path.join(_home, "claude.token")
    with open(_tok, "w") as f:
        f.write("tok-123\n")
    os.chmod(_tok, 0o644)
    try:
        d.claude_env()
        raise AssertionError("loose mode accepted")
    except d.ModelUnavailable:
        pass
    os.chmod(_tok, 0o600)
    assert d.claude_env()["CLAUDE_CODE_OAUTH_TOKEN"] == "tok-123"
finally:
    d.HOME = _old_home
    if _saved_env is not None:
        os.environ["CLAUDE_CODE_OAUTH_TOKEN"] = _saved_env
print("DISTILL OK (python %d.%d)" % sys.version_info[:2])
