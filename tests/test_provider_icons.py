"""Offline checks for desktop driver names, ACP instances and run projections."""
import importlib.util
import json
from pathlib import Path
import shutil
import sqlite3
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    icons = base / "agentcompanion.koplugin" / "icons"
    shutil.copytree(root / icons.parent.name / "icons", icons)
    path = shutil.copy(root / "companion.py", base)
    spec = importlib.util.spec_from_file_location("companion", path)
    c = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(c)
    for key in c._ICON_KEYS:
        assert (icons / (key + ".png")).read_bytes().startswith(b"\x89PNG")
    for driver in ("codex", "claudeAgent", "cursor", "grok", "fx", "kiro", "muse",
                   "pi", "opencode", "antigravity", "acpRegistry"):
        assert c.provider_icon(driver) in c._ICON_KEYS - {"generic"}, driver
    for key in c._ICON_KEYS:
        if key.startswith("acp-"):
            assert c.provider_icon("acpRegistry", {"config": {"agentId": key[4:]}}) == key
    assert c.provider_icon("openai") == "codex"
    assert c.provider_icon("../config") == "generic"
    assert c.provider_icon("acpRegistry", {"config": {"agentId": "future"}}) == "acpRegistry"
    c.SETTINGS_JSON = base / "fixture.json"
    instances = {
        "a": {"driver": "acpRegistry", "config": {"agentId": "github-copilot-cli"}},
        "b": {"driver": "acpRegistry", "config": {"source": "local", "commandPath": "hermes"}},
    }
    # An unrelated install with arbitrary instance IDs and no default accounts.
    for key in sorted(c._ICON_KEYS):
        if key.startswith("acp-"):
            instances["custom-" + key] = {"driver": "acpRegistry", "config": {"agentId": key[4:]}}
        elif key != "generic":
            instances["custom-" + key] = {"driver": key}
    c.SETTINGS_JSON.write_text(json.dumps({"providerInstances": instances}))
    c.STATE_DB = str(base / "test.sqlite")
    db = sqlite3.connect(c.STATE_DB)
    db.executescript("""
        CREATE TABLE orchestration_v2_projection_runs
        (thread_id, provider, provider_instance_id, ordinal);
        INSERT INTO orchestration_v2_projection_runs VALUES
        ('t','acpRegistry','a',1),('t','acpRegistry','b',2),('t','acpRegistry','a',3);
    """)
    db.close()
    assert c._load_thread_providers()["t"] == ["acp-github-copilot-cli", "hermes"]
    threads = [{"threadId": iid, "providerInstanceId": iid, "title": "Example"}
               for iid in instances if iid.startswith("custom-")]
    c._sync_seq = lambda: 1
    c.load_projects = lambda: {}
    original_cached = c.cached
    fixtures = {"list": threads, "archived": [], "waiting": []}

    def cached(name, *args):
        return fixtures[name] if name in fixtures else original_cached(name, *args)

    c.cached = cached
    rows = c.H._build_threads_payload(None)["threads"]
    assert len(rows) == len(threads) > 50
    for row in rows:
        iid = row["threadId"]
        expected = iid.removeprefix("custom-")
        assert row["providerIcons"] == [expected], iid
        limits = c._limits_from_sources([{"providerInstanceId": iid, "windows": [{"usedPercent": 5}]}])
        assert limits[0]["icon"] == expected, iid
    db = sqlite3.connect(c.STATE_DB)
    db.executescript("""
        CREATE TABLE orchestration_v2_projection_run_attempts
        (attempt_id, provider, run_id, provider_instance_id);
        INSERT INTO orchestration_v2_projection_run_attempts VALUES
        ('one','acpRegistry','r1','a'),('two','acpRegistry','r2','b');
        CREATE TABLE orchestration_v2_projection_provider_turns
        (thread_id, started_at, payload_json, run_attempt_id);
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
        ('t',strftime('%Y-%m-%dT%H:%M:%SZ','now'),'{"model":"test","turnTokenUsage":{"inputTokens":5}}','one'),
        ('t','2020-01-01T00:00:00Z','{"model":"test","turnTokenUsage":{"inputTokens":3}}','two');
    """)
    db.execute("ALTER TABLE orchestration_v2_projection_runs DROP COLUMN provider_instance_id")
    db.close()
    assert c._load_thread_providers()["t"] == ["acpRegistry"]
    c._load_rates = lambda: {}
    windows = c._build_usage_windows()
    assert windows[1]["providers"][0]["icon"] == "acp-github-copilot-cli"
    assert windows[0]["providers"][0]["icon"] == "acpRegistry"
    print("PASS", len(c._ICON_KEYS), "icon keys, ACP instances and legacy projection")
