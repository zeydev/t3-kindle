"""Read-only companion regression tests. Use fixtures and stub every mutation."""
import importlib.util
import io
import json
import os
import sqlite3
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import urlencode

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    script = Path(tmp) / "companion.py"
    script.write_bytes((root / "companion.py").read_bytes())
    spec = importlib.util.spec_from_file_location("offline_companion", script)
    c = importlib.util.module_from_spec(spec)
    home = Path(tmp) / "alternate profile"
    with patch.dict(os.environ, {"T3CODE_HOME": str(home)}):
        spec.loader.exec_module(c)
    assert Path(c.STATE_DB) == home / "userdata" / "statev2.sqlite"
    assert Path(c.SETTINGS_JSON).parent == Path(c.SERVER_RUNTIME).parent == Path(c.STATE_DB).parent
    other = importlib.util.module_from_spec(spec)
    with patch.dict(os.environ, {"T3CODE_HOME": str(home.parent / "second")}):
        spec.loader.exec_module(other)
    assert c.USAGE_CACHE_FILE != other.USAGE_CACHE_FILE
    c._usage_disk_save({0: {"providers": []}})
    assert c._usage_disk_load()[0] and other._usage_disk_load()[0] is None
    Path(c.USERDATA).mkdir(parents=True)
    h = object.__new__(c.H)
    h.send_json = lambda obj, code=200: (code, obj)
    h.request = SimpleNamespace(settimeout=lambda _: None)

    db = sqlite3.connect(c.STATE_DB)
    db.executescript("""
        CREATE TABLE orchestration_v2_projection_runs (thread_id,run_id,ordinal,status,payload_json);
        CREATE TABLE orchestration_v2_projection_turn_items (thread_id,ordinal,type,payload_json);
        CREATE TABLE projection_thread_messages (thread_id,text);
        INSERT INTO projection_thread_messages VALUES ('a','old content');
        INSERT INTO orchestration_v2_projection_runs VALUES
           ('a','r1',1,'queued','{"queuePosition":2}'), ('a','r2',2,'queued','{"queuePosition":1}');
    """)
    msg = "  Read [guide](https://example.org/doc) then **stop**.\r\n" + ("\u00e9" * 40000) + "  "
    values = [
        ("a", 1, "user_message", json.dumps({"runId": "r1", "text": msg})),
        ("a", 2, "user_message", json.dumps({"runId": "r2", "text": "second"})),
        ("b", 1, "assistant_message", json.dumps({"text": "Stra\u00dfe"})),
        ("a", 3, "command_execution", json.dumps({"text": "must not match"})),
        ("child", 1, "assistant_message", json.dumps({"text": "Stra\u00dfe"})),
    ]
    values.extend(("a", 4 + i, "user_message", "{}") for i in range(30))
    db.executemany("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?)", values)
    db.commit()
    # Naming a new chat can leave both the turn stream and its timestamps unchanged.
    with sqlite3.connect(":memory:") as live_db:
        live_db.executescript("""
            CREATE TABLE orchestration_v2_projection_threads
                (thread_id, title, updated_at, archived_at, deleted_at, payload_json);
            INSERT INTO orchestration_v2_projection_threads VALUES ('new','New thread','same',NULL,NULL,'{}');
            CREATE TABLE orchestration_v2_projection_turn_items (thread_id, ordinal, updated_at);
            CREATE TABLE orchestration_v2_projection_runs (thread_id, ordinal, status);
            CREATE TABLE orchestration_v2_projection_runtime_requests (thread_id, status);
        """)
        initial = c._thread_live("new", live_db)
        live_db.execute("UPDATE orchestration_v2_projection_threads SET title='Generated title'")
        named = c._thread_live("new", live_db)
        assert not initial["error"] and not named["error"]
        assert named["version"] != initial["version"] and named["title"] == "Generated title"
        assert c._thread_live("new", live_db)["version"] == named["version"]
    queue = c._queued_runs("a")
    assert [r["runId"] for r in queue] == ["r2", "r1"]
    assert queue[1]["fullText"] == msg and len(queue[1]["text"]) <= 203
    c._thread_list_source = lambda: [{"threadId": "a", "title": "Example"}, {"threadId": "b", "updatedAt": "1"},
                                     {"threadId": "child", "parentThreadId": "a"}]
    c.load_projects = lambda: {}
    c.load_settings_bits = lambda: {"providerInstances": {}}
    assert c._search_threads("STRASSE") == {"threadIds": ["b"], "contentOk": True}
    assert c._search_threads("example.org/doc")["threadIds"] == ["a"]
    assert not c._search_threads("must not match")["threadIds"]
    assert not c._search_threads("old content")["threadIds"]
    assert "b" in c._search_bodies
    original = c._search_bodies["b"]
    assert c._search_threads("STRASS")["threadIds"] == ["b"]
    assert c._search_bodies["b"] is original
    db.execute("UPDATE orchestration_v2_projection_turn_items SET payload_json=? WHERE thread_id='b'",
               (json.dumps({"text": "updated response"}),))
    db.commit()
    c._invalidate_mutation("b")
    assert c._search_threads("updated response")["threadIds"] == ["b"]
    assert not c._search_threads("STRASS")["threadIds"]
    with patch.object(c, "_SEARCH_BYTES", 1):
        c._search_bodies.clear()
        assert c._search_threads("updated response")["threadIds"] == ["b"]
        assert "b" not in c._search_bodies
    db.execute("ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN run_id")
    db.execute("INSERT INTO orchestration_v2_projection_runs VALUES ('b','live',1,'running','{}')")
    db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES ('b',2,'assistant_message',?,'live')",
               (json.dumps({"text": "partial"}),))
    db.commit()
    assert c._search_threads("partial")["threadIds"] == ["b"]
    assert not c._search_threads("responsepartial")["threadIds"]
    stable = c._search_bodies["b"]
    db.execute("UPDATE orchestration_v2_projection_turn_items SET payload_json=? WHERE run_id='live'",
               (json.dumps({"text": "changed in place"}),))
    db.commit()
    assert c._search_threads("changed in place")["threadIds"] == ["b"]
    assert c._search_bodies["b"] is stable
    db.execute("UPDATE orchestration_v2_projection_runs SET status='completed' WHERE run_id='live'")
    db.commit()
    assert c._search_threads("changed in place")["threadIds"] == ["b"]
    assert c._search_bodies["b"] is not stable
    db.execute("ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN status")
    db.executemany("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?)",
                   [("tools", n, "command_execution", '{"input":"npm test"}', "r", "completed")
                    for n in (15, 16)])
    db.commit()
    steps = c._thread_turn_items("tools", 1, db)[0]
    assert [step.get("ordinal") for step in steps] == [15, 16]
    db.execute("DROP TABLE orchestration_v2_projection_turn_items")
    assert c._search_threads("old content")["threadIds"] == ["a"]
    db.execute("DROP TABLE projection_thread_messages")
    assert c._search_threads("Example") == {"threadIds": ["a"], "contentOk": False}

    waits = sqlite3.connect(":memory:")
    waits.executescript("""
        CREATE TABLE orchestration_v2_projection_runs(thread_id, run_id, ordinal, status);
        CREATE TABLE orchestration_v2_projection_turn_items(thread_id, run_id, type, status, payload_json);
        CREATE TABLE orchestration_v2_projection_provider_threads(thread_id, provider_thread_id, payload_json);
        INSERT INTO orchestration_v2_projection_runs VALUES ('a','r',1,'running');
        INSERT INTO orchestration_v2_projection_turn_items VALUES
            ('a','r','subagent','running','{"origin":"app_owned"}'),
            ('a','old','command_execution','running','{}'),
            ('a','r','dynamic_tool','waiting','{"toolName":"mcp__t3_thread_wait","startedAt":"2026-12-18T12:00:00Z"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('a','p','{"pendingBackgroundTasks":[{"taskId":"t","kind":"command","awaited":true}]}'),
            ('a','other','{"pendingBackgroundTasks":[{"taskId":"u","kind":"monitor"}]}');
    """)
    assert c._task_wait(waits, "a", "running") == (True, "2026-12-18T12:00:00Z")
    assert c._task_wait(waits, "a", "completed", "p")[0]
    assert not c._task_wait(waits, "a", "completed", "other")[0]
    for mode in ("wait", "async"):
        waits.execute("UPDATE orchestration_v2_projection_turn_items SET payload_json=? WHERE type='dynamic_tool'",
                      (json.dumps(dict(toolName="delegate_task", input=dict(mode=mode))),))
        assert c._task_wait(waits, "a", "running")[0] == (mode == "wait")
    waits.execute("DELETE FROM orchestration_v2_projection_turn_items WHERE type='dynamic_tool'")
    assert not c._task_wait(waits, "a", "running")[0]
    assert c._sidebar_state(waits, "a", {}, "preparing") == "preparing"
    guest = {"guestShare": {"messages": [{"status": "pending"}]}}
    assert c._sidebar_state(waits, "a", guest, "running") == "request"
    waits.executescript("""
        UPDATE orchestration_v2_projection_provider_threads SET payload_json='{"goal":{"status":"active"}}';
        ALTER TABLE orchestration_v2_projection_runs ADD COLUMN payload_json;
        UPDATE orchestration_v2_projection_runs SET payload_json='{"rootNodeId":"root"}', status='failed';
        ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN node_id;
        ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN updated_at;
        ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN ordinal;
        ALTER TABLE orchestration_v2_projection_turn_items ADD COLUMN turn_item_id;
        INSERT INTO orchestration_v2_projection_turn_items VALUES
            ('a','r','error','failed','{"failure":{"class":"usage_limit"}}','child',1,1,'i');
    """)
    assert c._sidebar_state(waits, "a", {"activeProviderThreadId":"p"}, "running") == "goal"
    assert not c._sidebar_state(waits, "a", {}, "failed")
    waits.execute("UPDATE orchestration_v2_projection_turn_items SET node_id='root'")
    assert c._sidebar_state(waits, "a", {}, "failed") == "limited"
    waits.close()

    # Visits, renames, model changes and pinning can update a thread long
    # after a run finished. Only a subsequent successful result is Done.
    finished = dict(status="completed", completedAt="2026-12-18T01:00:00.000Z",
                    updatedAt="2026-12-18T02:00:00Z")
    assert c._sidebar_outcome(finished) == "completed"
    for visited in ("2026-12-18T01:00:00Z", "2026-12-18T09:30:00+08:00"):
        assert not c._sidebar_outcome(dict(finished, lastVisitedAt=visited))
    unseen = dict(finished, lastVisitedAt="2026-12-18T00:59:59.999Z")
    assert c._sidebar_outcome(unseen) == "completed"
    assert not c._sidebar_outcome(dict(unseen, waitingForInput=True))
    assert not c._sidebar_outcome(dict(unseen, waitingOnTask=True))
    for status in ("running", "completed"):
        waiting = dict(status=status, waitingOnTask=True)
        assert c.derive_section(waiting) == "working"
        assert c.derive_section(dict(waiting, waitingForInput=True)) == "active"
    assert c.derive_section(dict(status="completed", waitingOnTask=False)) == "active"
    assert c.derive_section(dict(status="running")) == "working"
    assert not c._sidebar_outcome(dict(unseen, completedAt=None))
    for state in ("running", "queued", "waiting", "cancelled"):
        assert not c._sidebar_outcome(dict(unseen, status=state))
    for state in ("failed", "interrupted"):
        assert c._sidebar_outcome(dict(unseen, status=state)) == state

    idle = {"threads": [{"threadId": "a", "status": "completed"}], "seq": "100"}
    c.cache["threads"] = (time.time() - 3600, idle)
    old = c._sync_version(100)
    assert old.startswith("h") and c._sync_version(101) == "101"
    assert c._sync_version(101) != old
    grouped = {"threads": [dict(idle["threads"][0], group={"id": "g", "name": "Test"})], "seq": "100"}
    c.cache["threads"] = (time.time(), grouped)
    assert c._sync_version(100) != old
    active = {"threads": [{"threadId": "a", "status": "running"}], "seq": "100"}
    c.cache["threads"] = (time.time() - 5, active)
    with patch.object(c, "_swr_spawn") as refresh:
        assert c._sync_version(101, h._build_threads_payload) == c._sync_version(100)
        refresh.assert_called_once_with("threads", 4, h._build_threads_payload)
    c.cache["threads"] = (time.time() - 40, active)
    assert c._sync_version(101, h._build_threads_payload) == "101"
    dispatched = []
    c.dispatch_command = lambda cmd: (True, dispatched.append(cmd) or "ok")
    group = {"id": "g_1", "name": "Reader", "icon": {"kind": "emoji", "emoji": "A"}}
    assert c.derive_section(dict(status="running", group=group)) == "active"
    assert c.derive_section(dict(status="running", group=group, pinned=True)) == "pinned"
    assert c.derive_section(dict(group=group, settled=True)) == "settled"
    with patch.object(c, "dispatch_command", return_value=(True, "ok")) as send:
        assert h.thread_action("a", "group", extra={"group": json.dumps(group), "expectedGroup": "null"})[0]
        send.assert_called_once_with({"type": "thread.group.set", "threadId": "a",
                                      "group": group, "expectedGroup": None})
        assert h.thread_action("a", "group", extra={"group": "null", "expectedGroup": json.dumps(group)})[0]
        assert send.call_args.args[0]["group"] is None and send.call_args.args[0]["expectedGroup"] == group
        assert h.thread_action("a", "group", extra={"group": '{"name":"New"}', "expectedGroup": "null"})[0]
        assert send.call_args.args[0]["group"]["id"]
        for bad in ("", "[]", "{}", '{"id":"bad id","name":"x"}', json.dumps({"name": "x"*81})):
            assert not h.thread_action("a", "group", extra={"group": bad, "expectedGroup": "null"})[0]
        assert send.call_count == 3
    c._t3_ws_rpc = lambda *args, **kw: {}
    assert h.thread_action("a", "force_stop")[0]  # queued only
    db.execute("UPDATE orchestration_v2_projection_runs SET status='running' WHERE run_id='r2'")
    db.commit()
    assert not h.thread_action("a", "force_stop")[0]  # malformed result
    db.execute("DROP TABLE orchestration_v2_projection_runs")
    db.close()
    assert not h.thread_action("a", "force_stop")[0]  # unknown DB state

    def post(endpoint, form, extra=0):
        body = urlencode(form).encode()
        h.path = "/api/" + endpoint
        h.rfile = io.BytesIO(body)
        h.headers = {"Authorization": "Bearer " + c.TOKEN, "Content-Length": str(len(body) + extra)}
        return h.do_POST()

    with patch.object(c.subprocess, "Popen") as spawn:
        proc = spawn.return_value
        proc.returncode = 0
        proc.communicate.return_value = (b'{"threadId":"new"}', b"")
        for endpoint in ("threads", "t/a/send"):
            code, result = post(endpoint, {"projectId": "demo", "text": msg})
            assert code == 200 and result["ok"]
            assert ("--generate-title" in spawn.call_args.args[0]) == (endpoint == "threads")
            if endpoint.endswith("/send"):
                projected = c._summarize_item("user_message", "completed", {"text": msg})
                assert result["promptDigest"] == projected["promptDigest"]
            assert spawn.call_args.args[0][5 if c.T3_BIN else 4] == "-" and msg not in spawn.call_args.args[0]
            assert spawn.call_args.kwargs["stdin"] == c.subprocess.PIPE
            assert spawn.call_args.kwargs["env"]["T3CODE_HOME"] == str(home)
            assert proc.communicate.call_args.kwargs["input"] == msg.encode("utf-8")
        code, result = post("t/a/action", {"action": "queue_edit", "runId": "r1", "text": msg})
        assert code == 200 and result["ok"] and dispatched[-1]["text"] == msg
        for endpoint in ("threads", "t/a/send", "t/a/action"):
            fields = {"action": "queue_edit", "runId": "r1", "projectId": "demo", "text": msg}
            assert post(endpoint, fields, extra=5)[0] == 400
            assert post(endpoint, fields, extra=1048576)[0] == 413
        assert spawn.call_count == 2 and len(dispatched) == 1
        code, result = post("threads", {"projectId": "demo", "text": msg, "title": "Chosen name"})
        assert code == 200 and result["ok"]
        args = spawn.call_args.args[0]
        assert "--generate-title" not in args and args[args.index("--title") + 1] == "Chosen name"
        print("PASS automatic titles only for new chats without an explicit name")

    code, result = post("t/a/action", {"action": "group", "group": "null", "expectedGroup": json.dumps(group)})
    assert code == 200 and result["ok"] and dispatched[-1] == {
        "type": "thread.group.set", "threadId": "a", "group": None, "expectedGroup": group}

    # /api/commands exposes a deduplicated, bounded catalog and no private paths.
    code, catalog = h.api_commands()
    assert code == 200 and catalog == {"ok": True, "items": [], "source": "t3-cache"}
    cache_dir = home / "caches"
    cache_dir.mkdir()
    (cache_dir / "alpha.json").write_text(json.dumps({
        "slashCommands": [
            None, {"name": 5},
            {"name": "review", "description": "Review changes", "path": "/private/alpha"},
            {"name": "x" * 120, "description": "d" * 300},
        ],
        "skills": [
            {"name": "review", "description": "duplicate skill"},
            {"name": "lint", "description": "Lint code", "enabled": True, "sourcePath": "/private/skill"},
            {"name": "default-on", "description": "Enabled by default"},
            {"name": "disabled", "description": "Off", "enabled": False},
        ],
    }), encoding="utf-8")
    (cache_dir / "beta.json").write_text(json.dumps({
        "slashCommands": [{"name": "review", "description": "later duplicate"}, {"name": "deploy"}],
        "skills": [{"name": "lint", "description": "later lint"}],
    }), encoding="utf-8")
    (cache_dir / "broken.json").write_text("{", encoding="utf-8")
    (cache_dir / "notes.txt").write_text("ignored", encoding="utf-8")
    code, catalog = h.api_commands()
    assert code == 200 and catalog["ok"] is True and catalog["source"] == "t3-cache"
    assert [(i["prefix"], i["name"], i["provider"], i["description"]) for i in catalog["items"]] == [
        ("/", "review", "alpha", "Review changes"),
        ("/", "x" * 96, "alpha", "d" * 240),
        ("/", "lint", "alpha", "Lint code"),
        ("/", "default-on", "alpha", "Enabled by default"),
        ("/", "deploy", "beta", ""),
    ]
    assert all(set(i) == {"name", "prefix", "description", "provider"} for i in catalog["items"])
    assert "/private" not in json.dumps(catalog)
    print("PASS /api/commands catalog: missing cache, dedupe, bounds, disabled skills and private fields")
    print("PASS V2 and legacy search, degraded mode, queue ordering and raw edits, idle sync, "
          "force stop, long UTF-8 stdin, incomplete/oversized requests and profile routing")
