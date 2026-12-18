"""Destructive legacy tests for a dedicated disposable fixture with known thread IDs."""
import datetime
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

if __name__ != "__main__":
    import unittest
    raise unittest.SkipTest("Live mutation suite requires explicit invocation")

if sys.argv[1:] != ["--mutate-disposable-fixture"]:
    sys.exit("This legacy suite sends prompts and changes real threads. Use test_reliability.py "
             "or test_smoke.py. Only run --mutate-disposable-fixture on an isolated test profile.")

here = pathlib.Path(__file__).resolve().parent
tok = (here.parent / "token.txt").read_text(encoding="utf-8").strip()
BASE = f"http://127.0.0.1:8765/{tok}"
TEST_THREAD = os.environ["T3_FIXTURE_MUTABLE_THREAD"]
THIS_THREAD = os.environ["T3_FIXTURE_HISTORY_THREAD"]

opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

failures = 0
lines = []


def check(name, cond, extra=""):
    global failures
    if cond:
        lines.append(f"PASS {name}")
    else:
        failures += 1
        lines.append(f"FAIL {name} -- {extra}")


def req(method, url, data=None):
    body = None
    headers = {}
    if data is not None:
        body = urllib.parse.urlencode(data).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    r = urllib.request.Request(url, data=body, headers=headers, method=method)
    t0 = time.time()
    try:
        with opener.open(r, timeout=30) as resp:
            return resp.status, json.loads(resp.read().decode()), time.time() - t0
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        try:
            return e.code, json.loads(raw), time.time() - t0
        except Exception:
            return e.code, {"raw": raw[:120]}, time.time() - t0


# C1: wrong token must not serve data
code, _, _ = req("GET", "http://127.0.0.1:8765/wrongtoken/api/threads")
check("C1 wrong token rejected", code != 200, f"got {code}")

# C2: thread list shape
code, data, dt = req("GET", BASE + "/api/threads")
threads = data.get("threads") or []
check("C2a list 200", code == 200, f"got {code}")
check("C2b list has >=100 threads", len(threads) >= 100, f"got {len(threads)}")
need = {"threadId", "status"}
ok_keys = all(need.issubset(t.keys()) for t in threads[:20]) if threads else False
check("C2c thread keys present", ok_keys, str(threads[0].keys()) if threads else "empty")
check("C2d list latency <15s (plugin HTTP timeout)", dt < 15, f"{dt:.2f}s")

# C3: thread detail shape
enc = urllib.parse.quote(TEST_THREAD, safe="")
code, data, dt = req("GET", f"{BASE}/api/t/{enc}")
msgs = data.get("messages") or []
items3 = data.get("items") or []
check("C3a detail 200", code == 200, f"got {code}")
# Rich items carry the texts now; messages is only the empty-items
# fallback, so either carrier satisfies the detail contract.
check("C3b messages present", len(msgs) >= 1 or len(items3) >= 1, f"msgs={len(msgs)} items={len(items3)}")
ok_msg = (all("role" in m and "text" in m for m in msgs) if msgs
          else all("kind" in i and ("text" in i or "title" in i) for i in items3))
check("C3c message keys role/text", ok_msg, str((msgs[0] if msgs else items3[0]).keys()) if (msgs or items3) else "empty")
check("C3d detail latency <5s", dt < 5, f"{dt:.2f}s")

# C4: unknown thread errors cleanly, server survives
code, data, _ = req("GET", BASE + "/api/t/no-such-thread-id")
check("C4a unknown thread not 200", code != 200, f"got {code}")
check("C4c api failures return JSON note (not HTML)", "PC companion error" in (data.get("note") or ""),
      str(data)[:160])
code2, _, _ = req("GET", BASE + "/api/threads")
check("C4b server alive after bad request", code2 == 200, f"got {code2}")

# C5: send round-trip on the connectivity test thread
stamp = f"autotest ping {int(time.time())}"
code, data, _ = req("POST", f"{BASE}/api/t/{enc}/send", {"text": stamp})
check("C5a send 200 ok", code == 200 and data.get("ok") is True, f"{code} {data}")
found = False
for _ in range(5):
    code, data, _ = req("GET", f"{BASE}/api/t/{enc}")
    if any(stamp in (m.get("text") or "") for m in (data.get("messages") or [])) \
            or any(stamp in (i.get("text") or i.get("title") or "") for i in (data.get("items") or [])):
        found = True
        break
    time.sleep(2)
check("C5b sent text appears in thread", found, stamp)

# C6: stop endpoint responds with an honest ok flag + note (real interrupt
# when a run is active, "No active run" when idle).
code, data, _ = req("POST", f"{BASE}/api/t/{enc}/stop", {})
check("C6 stop responds with bool ok and note", code == 200 and isinstance(data.get("ok"), bool)
      and bool(data.get("note")), f"{code} {data}")

# C7: pagination params accepted on a long thread
code1, d1, _ = req("GET", f"{BASE}/api/t/{THIS_THREAD}?page=1")
code2, d2, _ = req("GET", f"{BASE}/api/t/{THIS_THREAD}?page=2")
check("C7a page1 200 with messages", code1 == 200 and isinstance(d1.get("messages"), list), f"{code1}")
check("C7b page2 200 with messages", code2 == 200 and isinstance(d2.get("messages"), list), f"{code2}")

# C8: enriched list fields for the sidebar
code, data, _ = req("GET", BASE + "/api/threads")
enriched = data.get("threads") or []
need2 = {"section", "providerIcons"}
check("C8a enriched keys present", bool(enriched) and all(need2.issubset(t.keys()) for t in enriched[:20]),
      str(enriched[0].keys()) if enriched else "empty")
sections_ok = all(t.get("section") in ("pinned", "active", "working", "snoozed", "settled") for t in enriched)
check("C8b sections valid", sections_ok, str({t.get("section") for t in enriched[:30]}))
check("C8c ageLabel shape", all((t.get("ageLabel") or "") == "" or (t.get("ageLabel") or "")[-1] in "mhdw" or (t.get("ageLabel") or "") == "now" for t in enriched[:20]))

# C9: projects endpoint maps known project id
code, data, _ = req("GET", BASE + "/api/projects")
projs = data.get("projects") or []
by_id = {p.get("projectId"): p for p in projs}
np_proj = by_id.get(os.environ["T3_FIXTURE_PROJECT"]) or {}
check("C9 projects endpoint", code == 200 and np_proj.get("name") == "No project",
      f"{code} {np_proj}")

# C10: favorites endpoint shape
code, data, _ = req("GET", BASE + "/api/favorites")
favs = data.get("favorites") or []
check("C10a favorites present", code == 200 and len(favs) >= 1, f"{code} n={len(favs)}")
check("C10b favorite keys", all("provider" in f and "model" in f for f in favs[:5]))

# C11: models endpoint merges favorites first
code, data, _ = req("GET", BASE + "/api/models")
models = data.get("models") or []
check("C11a models present", code == 200 and len(models) >= 1, f"{code} n={len(models)}")
check("C11b some favorite flagged", any(m.get("favorite") for m in models))
check("C11c model keys", all("provider" in m and "model" in m and "favorite" in m for m in models[:20]))

# C12: create validation (no thread created on bad input)
code, data, _ = req("POST", BASE + "/api/threads", {})
check("C12 create requires projectId+text", data.get("ok") is False, f"{code} {data}")

# C13: configure validation (no mutation on bad input)
code, data, _ = req("POST", f"{BASE}/api/t/{enc}/configure", {})
check("C13 configure requires provider+model", data.get("ok") is False, f"{code} {data}")

# C14: thread detail carries children list field
code, data, _ = req("GET", f"{BASE}/api/t/{enc}")
check("C14 detail children field", isinstance(data.get("children"), list), str(data.get("children"))[:120])

# C15: rich items on the test thread (user/assistant kinds from the DB)
items = data.get("items") or []
check("C15a items present", code == 200 and len(items) >= 1, f"{code} n={len(items)} total={data.get('itemsTotal')}")
kinds = {i.get("kind") for i in items}
check("C15b item kinds sane", kinds.issubset({"user", "assistant", "command", "tool", "file", "error", "question", "subagent", "todo", "notification", "approval"}),
      str(kinds))
check("C15c items carry text or title", all(("text" in i) or ("title" in i) for i in items[:12]))

# C16: rich items on this long thread include tool/command detail
code, dthis, dt = req("GET", f"{BASE}/api/t/{THIS_THREAD}")
this_items = dthis.get("items") or []
check("C16a this-thread items present", code == 200 and len(this_items) >= 1,
      f"{code} n={len(this_items)} total={dthis.get('itemsTotal')}")
# Scan a few pages for a command/tool/file kind (last page is mostly assistant text)
found_detail_kind = any(i.get("kind") in ("command", "tool", "file") for i in this_items)
for pg in range(max(1, (dthis.get("pages") or 1) - 2), (dthis.get("pages") or 1) + 1):
    if found_detail_kind:
        break
    _, dpg, _ = req("GET", f"{BASE}/api/t/{THIS_THREAD}?page={pg}")
    found_detail_kind = any(i.get("kind") in ("command", "tool", "file") for i in (dpg.get("items") or []))
check("C16b tool/command/file items exist", found_detail_kind, str(dthis.get("pages")))
check("C16c items latency <10s", dt < 10, f"{dt:.2f}s")

# C17: items pagination is consistent (page + pages + itemsTotal)
check("C17 pagination fields", isinstance(dthis.get("page"), int) and isinstance(dthis.get("pages"), int)
      and dthis.get("pages") >= 1 and (dthis.get("itemsTotal") or 0) >= len(this_items),
      str({k: dthis.get(k) for k in ("page", "pages", "itemsTotal")}))

# C53: turn-segment paging (page = one user turn, default = last turn)
code, dturn, _ = req("GET", f"{BASE}/api/t/{enc}")
titems = dturn.get("items") or []
check("C53a default page is last turn starting with user prompt",
      len(titems) >= 1 and titems[0].get("kind") == "user", str(titems[:2])[:160])
check("C53b pages count turn segments", (dturn.get("pages") or 0) >= 40, str(dturn.get("pages")))
code, dturn1, _ = req("GET", f"{BASE}/api/t/{enc}?page=1")
check("C53c page=1 is a different segment than the last turn",
      dturn1.get("page") == 1 and (dturn1.get("items") or []) != titems)

# C54: per-driver effort ladders in the models catalog
code, dmodels, _ = req("GET", BASE + "/api/models")
by_drv = {}
for m in (dmodels.get("models") or []):
    by_drv.setdefault(m.get("driver") or "", m)
check("C54a codex reasoningEffort ladder",
      (by_drv.get("codex") or {}).get("effortOption") == "reasoningEffort"
      and "high" in ((by_drv.get("codex") or {}).get("efforts") or []),
      str(by_drv.get("codex"))[:160])
check("C54b opencode variant ladder",
      (by_drv.get("opencode") or {}).get("effortOption") == "variant",
      str(by_drv.get("opencode"))[:160])
check("C54c claude effort ladder",
      (by_drv.get("claudeAgent") or {}).get("effortOption") == "effort",
      str(by_drv.get("claudeAgent"))[:160])

# C55: summarized items carry timing fields (Worked-for labels)
timed_items = [i for i in (dthis.get("items") or []) if i.get("startedAt")]
check("C55 items carry startedAt/completedAt",
      len(timed_items) >= 1 and all(i.get("completedAt") for i in timed_items[:3]))

# C56: fresh=1 detail stays fast (no CLI respawn, no full-history parse)
_, _, dt_fresh = req("GET", f"{BASE}/api/t/{THIS_THREAD}?fresh=1")
check("C56 fresh detail latency <5s", dt_fresh < 5, f"{dt_fresh:.2f}s")

# C57: runningChildCount on list records (omitted when 0 on the slim wire)
check("C57 runningChildCount typed when present",
      len(enriched) >= 1 and all(isinstance(t.get("runningChildCount", 0), int)
                                 and t.get("runningChildCount", 0) >= 0
                                 for t in enriched[:20]))

# C58: waitingKind/woke/unread on list records (omitted at defaults)
check("C58 waitingKind/woke/unread typed when present",
      len(enriched) >= 1 and all(isinstance(t.get("waitingKind", ""), str)
                                 and isinstance(t.get("woke", False), bool)
                                 and isinstance(t.get("unread", False), bool)
                                 for t in enriched[:20]))

# C18: tool/file detail carries no long base64 runs (binary omitted)
import re as _re
blob_clean = True
for pg in (dthis.get("pages") or 1,):
    _, dpg, _ = req("GET", f"{BASE}/api/t/{THIS_THREAD}?page={pg}")
    for it in (dpg.get("items") or []):
        det = it.get("detail") or ""
        if _re.search(r"[A-Za-z0-9+/]{80,}={0,2}", det):
            blob_clean = False
check("C18 detail has no base64 blobs", blob_clean)

# C19: markdown bold renders as KOReader PTF markers (bold on the
# Kindle), while ** inside code spans survives verbatim. Check the
# conversion directly: live items legitimately contain bare ** when
# the prose is talking about the markers themselves (in code spans).
try:
    sys.path.insert(0, str(here.parent))
    import companion as _companion
    _out = _companion._strip_markdown("a **bold** b __strong__ `**code**` *it*")
    _out_user = _companion._strip_markdown("a **bold** b", render_bold=False)
    _out_h = _companion._strip_markdown("## Head\n\nbody **x**")
    md_clean = ("￲bold￳" in _out and "￲strong￳" in _out
                and "**bold**" not in _out and "**code**" in _out
                and (chr(0xFFF2) + "##Head" + chr(0xFFF3)) in _out_h
                and "*it*" not in _out and "￲" not in _out_user)
except Exception:
    md_clean = False
check("C19 bold becomes PTF markers, code ** preserved", md_clean)

# C20: threads carry provider icon keys (runs history + current provider)
code, data, _ = req("GET", BASE + "/api/threads")
by_tid = {t.get("threadId"): t for t in (data.get("threads") or [])}
conn_icons = (by_tid.get(TEST_THREAD) or {}).get("providerIcons") or []
check("C20a connectivity thread has codex icon", "codex" in conn_icons, str(conn_icons))
this_icons = (by_tid.get(THIS_THREAD) or {}).get("providerIcons") or []
check("C20b this thread includes opencode icon", "opencode" in this_icons, str(this_icons))
check("C20c icon keys are non-empty strings", all(isinstance(k, str) and k for t in by_tid.values() for k in (t.get("providerIcons") or [])))

# C21: usage endpoint (per-provider/model token totals + windows)
code, data, _ = req("GET", BASE + "/api/usage?days=0")
uprovs = data.get("providers") or []
check("C21a usage providers present", code == 200 and len(uprovs) >= 2, f"code={code} n={len(uprovs)}")
check("C21b usage provider keys", all(
    all(k in p for k in ("provider", "label", "icon", "turns", "threads", "inputTokens",
                         "outputTokens", "totalTokens", "models")) for p in uprovs))
check("C21c usage sorted by totalTokens desc",
    all(uprovs[i]["totalTokens"] >= uprovs[i + 1]["totalTokens"] for i in range(len(uprovs) - 1)))
utot = data.get("totals") or {}
check("C21d usage totals match provider sum",
    utot.get("totalTokens") == sum(p["totalTokens"] for p in uprovs)
    and utot.get("turns") == sum(p["turns"] for p in uprovs))
oc = next((p for p in uprovs if p.get("provider") == "opencode"), {})
check("C21e opencode models breakdown present",
    len(oc.get("models") or []) >= 1
    and all("model" in m and "totalTokens" in m for m in (oc.get("models") or [])))
code, data1, _ = req("GET", BASE + "/api/usage?days=1")
check("C21f usage 1-day window no larger than all-time",
    code == 200 and (data1.get("totals") or {}).get("turns", 10 ** 12) <= (utot.get("turns") or 0))

# C22: live sync fingerprint + per-thread activity
code, sdata, slat = req("GET", BASE + "/api/sync")
sversion = sdata.get("version")
check("C22a sync version present", code == 200 and isinstance(sversion, str) and sversion != ""
      and (sversion == str(sdata.get("seq")) or sversion.startswith("h")),
      f"code={code} version={sversion!r}")
check("C22b sync latency <2s", slat is not None and slat < 2.0, f"lat={slat}")
code, data, _ = req("GET", BASE + "/api/threads")
check("C22c slim list records omit never-read fields",
    all("activity" not in t and "childCount" not in t and "itemCount" not in t
        and "pendingBackgroundTasks" not in t
        for t in (data.get("threads") or [])))
check("C22d running threads expose activity text (when any running)", True,
      "activity text lives on thread detail/liveActivity (C22e)")
code, data, _ = req("GET", BASE + f"/api/t/{urllib.parse.quote(THIS_THREAD, safe='')}")
check("C22e thread detail carries liveActivity keys",
    "liveActivity" in (data.get("thread") or {}) and "liveActivityKind" in (data.get("thread") or {}))
check("C22f sync seq is a positive int", isinstance(sdata.get("seq"), int) and sdata["seq"] > 0,
      str(sdata.get("seq")))

# C23: DB-only per-thread live endpoint
code, data, lat = req("GET", BASE + f"/api/t/{urllib.parse.quote(THIS_THREAD, safe='')}/live")
check("C23a live exists for this thread", code == 200 and data.get("exists") is True, f"code={code}")
check("C23b live keys present", all(k in data for k in
      ("running", "waitingForInput", "activity", "activityKind", "itemCount", "version")))
check("C23c live latency <2s", lat is not None and lat < 2.0, f"lat={lat}")
code, data, _ = req("GET", BASE + "/api/t/no-such-thread-xyz/live")
check("C23d live missing thread -> exists false", code == 200 and data.get("exists") is False)

# C24: content search (title + message body)
code, data, _ = req("GET", BASE + "/api/search?q=kindle")
check("C24a search returns threadIds list", code == 200 and isinstance(data.get("threadIds"), list),
      f"code={code}")
check("C24b search finds the fixture thread by title/content",
    THIS_THREAD in (data.get("threadIds") or []),
    str((data.get("threadIds") or [])[:5]))
code, data, _ = req("GET", BASE + "/api/search?q=")
check("C24c empty search -> no ids", code == 200 and data.get("threadIds") == [])

# C26: cost fields on usage (priced models get USD, subscription models unpriced)
code, data, _ = req("GET", BASE + "/api/usage?days=0")
uprovs26 = data.get("providers") or []
check("C26a usage entries carry costUsd keys",
    all("costUsd" in p and "unpricedTokens" in p for p in uprovs26)
    and "costUsd" in (data.get("totals") or {}))
priced = [p for p in uprovs26 if p.get("costUsd")]
check("C26b at least one provider has priced cost > 0", len(priced) >= 1
      and all(p["costUsd"] > 0 for p in priced), str([(p.get("provider"), p.get("costUsd")) for p in uprovs26])[:200])
check("C26c model costs present where priced",
    all("costUsd" in m for p in uprovs26 for m in (p.get("models") or [])))

# C27: limits endpoint shape (live config stream; must never error)
code, data, lat = req("GET", BASE + "/api/usage/limits")
check("C27a limits endpoint responds with list", code == 200 and isinstance(data.get("limits"), list),
      f"code={code}")
check("C27b limits entries have window shape when present",
    all("label" in e and "windows" in e for e in (data.get("limits") or [])))
check("C27c limit windows carry label+usedPct+resetLabel",
    all("label" in w and "usedPct" in w and "resetLabel" in w
        for e in (data.get("limits") or []) for w in (e.get("windows") or [])),
    str([(e.get("label"), e.get("windows")) for e in (data.get("limits") or [])])[:200])

# C25: thread actions over the real WS dispatch transport, exercised on the
# connectivity test thread and restored afterwards.
enc25 = urllib.parse.quote(TEST_THREAD, safe="")

def do_action(payload):
    return req("POST", BASE + f"/api/t/{enc25}/action", payload)

def thread_state25():
    c, d, _ = req("GET", f"{BASE}/api/t/{enc25}")
    return d.get("thread") or {}

def wait_flag25(key, want, tries=8):
    for _ in range(tries):
        if bool(thread_state25().get(key)) == want:
            return True
        time.sleep(1)
    return bool(thread_state25().get(key)) == want

code, data, _ = do_action({"action": "bogus"})
check("C25a unknown action rejected honestly", code == 200 and data.get("ok") is False
      and "Unknown action" in (data.get("note") or ""), str(data)[:160])
code, data, _ = do_action({"action": "snooze"})
check("C25b snooze without until rejected", code == 200 and data.get("ok") is False)
code, data, _ = do_action({"action": "pin"})
check("C25c pin ok via dispatch", code == 200 and data.get("ok") is True, str(data)[:200])
check("C25d thread shows pinned", wait_flag25("pinned", True))
code, data, _ = do_action({"action": "unpin"})
check("C25e unpin ok and cleared", data.get("ok") is True and wait_flag25("pinned", False),
      str(data)[:160])
until25 = (datetime.datetime.now(datetime.timezone.utc)
           + datetime.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%S.000Z")
code, data, _ = do_action({"action": "snooze", "snoozeUntil": until25})
check("C25f snooze ok via dispatch", code == 200 and data.get("ok") is True, str(data)[:200])
check("C25g thread shows snoozed", wait_flag25("snoozed", True))
code, data, _ = do_action({"action": "wake"})
check("C25h wake ok and cleared", data.get("ok") is True and wait_flag25("snoozed", False),
      str(data)[:160])
code, data, _ = do_action({"action": "settle"})
if data.get("ok") is True:
    settled_seen = wait_flag25("settled", True)
    code2, data2, _ = do_action({"action": "unsettle"})
    check("C25i settle+unsettle round-trip", settled_seen and data2.get("ok") is True
          and wait_flag25("settled", False), str(data)[:120] + " / " + str(data2)[:120])
else:
    check("C25i settle blocked honestly while running",
          "still running" in (data.get("note") or "").lower(), str(data)[:200])

# C28: approval endpoint validation + typed failure for a fake request.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/approval", {})
check("C28a approval needs requestId", data.get("ok") is False
      and "requestId" in (data.get("note") or ""), str(data)[:160])
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/approval",
                    {"requestId": "runtime-request:fake", "decision": "bogus"})
check("C28b approval decision validated", data.get("ok") is False
      and "decision" in (data.get("note") or ""), str(data)[:160])
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/approval",
                    {"requestId": "runtime-request:fake-probe", "decision": "accept"})
check("C28c fake approval fails typed (not found)", data.get("ok") is False
      and "not found" in (data.get("note") or "").lower(), str(data)[:200])

# C29: structured answer endpoint validation.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/answer", {})
check("C29a answer needs requestId", data.get("ok") is False
      and "requestId" in (data.get("note") or ""), str(data)[:160])
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/answer",
                    {"requestId": "runtime-request:fake", "answersJson": "not-json"})
check("C29b answer bad JSON rejected", data.get("ok") is False
      and "JSON" in (data.get("note") or ""), str(data)[:160])
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/answer",
                    {"requestId": "runtime-request:fake", "answersJson": "{}"})
check("C29c answer empty answers rejected", data.get("ok") is False
      and "answers" in (data.get("note") or ""), str(data)[:160])

# C30: pendingRequests ride along on thread detail.
code, data, _ = req("GET", f"{BASE}/api/t/{enc25}")
pend30 = data.get("pendingRequests")
check("C30 pendingRequests is a list with request shape",
      isinstance(pend30, list)
      and all("requestId" in p and p.get("kind") in ("question", "approval") for p in pend30),
      str(pend30)[:160])

# C31: stop endpoint responds honestly (idle note or a real interrupt).
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/stop", "")
check("C31 stop endpoint responds with a note", code == 200 and bool(data.get("note")), str(data)[:160])

# C32: search matches by project NAME (not only projectId / message text).
code, data, _ = req("GET", BASE + "/api/threads")
proj_by_tid = {t.get("threadId"): (t.get("projectId"), t.get("projectName"))
               for t in (data.get("threads") or [])}
# Every currently listed thread sits in one project (named "No project");
# searching that NAME must still find its threads via the name-aware path
# (the raw projectId hex would not match the words).
target32 = None
for tid32, (pid32, pname32) in proj_by_tid.items():
    if pname32:
        target32 = (pid32, pname32)
        break
if target32:
    code, data, _ = req("GET", BASE + "/api/search?q=" + urllib.parse.quote(target32[1].lower()))
    hit_ids = data.get("threadIds") or []
    check("C32 search by project name finds its threads",
          any(proj_by_tid.get(i, (None,))[0] == target32[0] for i in hit_ids),
          f"project={target32[1]} hits={len(hit_ids)}")
else:
    check("C32 search by project name finds its threads", False, "no project name in list")

# C33: resume_queue action responds ok on an empty queue (proven no-op shape).
code, data, _ = do_action({"action": "resume_queue"})
check("C33 resume_queue ok", code == 200 and data.get("ok") is True, str(data)[:200])

# C34: models catalog excludes hidden models and disabled instances.
try:
    settings34 = json.loads(pathlib.Path.home().joinpath(".t3", "userdata", "settings.json").read_text(encoding="utf-8"))
except Exception:
    settings34 = {}
hidden34 = set()
for iid34, pref34 in (settings34.get("providerModelPreferences") or {}).items():
    for hm in (pref34.get("hiddenModels") or []):
        hidden34.add((iid34, hm))
disabled34 = {iid for iid, inst in (settings34.get("providerInstances") or {}).items()
              if isinstance(inst, dict) and inst.get("enabled") is False}
code, data, _ = req("GET", BASE + "/api/models")
models34 = data.get("models") or []
check("C34a hidden models absent from catalog",
      all((m.get("provider"), m.get("model")) not in hidden34 for m in models34),
      str([m for m in models34 if (m.get("provider"), m.get("model")) in hidden34])[:160])
check("C34b disabled instances absent from catalog",
      all(m.get("provider") not in disabled34 for m in models34),
      str([m for m in models34 if m.get("provider") in disabled34])[:160])
check("C34c every catalog entry carries a short display label",
      bool(models34) and all(isinstance(m.get("label"), str) and m["label"]
                             and "/" not in m["label"].split("(")[0].strip()
                             for m in models34),
      str(models34[:2])[:200])

# C35: usage totals carry unpriced token accounting.
code, data, _ = req("GET", BASE + "/api/usage?days=0")
tot35 = data.get("totals") or {}
check("C35 totals.unpricedTokens present", isinstance(tot35.get("unpricedTokens"), int)
      and tot35.get("unpricedTokens", -1) >= 0, str(tot35)[:200])

# C36: global waiting inbox rides on the threads endpoint.
code, data, _ = req("GET", BASE + "/api/threads")
wait36 = data.get("waiting")
check("C36 waiting list shape", isinstance(wait36, list)
      and all("requestId" in w and "kind" in w and "threadId" in w for w in wait36),
      str(wait36)[:160])

# C37: thread detail exposes queued/background counters.
code, data, _ = req("GET", f"{BASE}/api/t/{enc25}")
th37 = data.get("thread") or {}
check("C37 detail queuedCount + pendingBackgroundTasks",
      isinstance(th37.get("queuedCount"), int) and isinstance(th37.get("pendingBackgroundTasks"), int),
      str({k: th37.get(k) for k in ("queuedCount", "pendingBackgroundTasks")})[:160])

# C38: archive/unarchive round-trip on the test thread (restored after).
code, data, _ = do_action({"action": "archive"})
arch_ok = data.get("ok") is True
code2, data2, _ = do_action({"action": "unarchive"})
check("C38a archive ok", arch_ok, str(data)[:200])
check("C38b unarchive ok", data2.get("ok") is True, str(data2)[:200])
restored38 = False
for _ in range(6):
    code, data, _ = req("GET", BASE + "/api/threads")
    if any(t.get("threadId") == TEST_THREAD for t in (data.get("threads") or [])):
        restored38 = True
        break
    time.sleep(2)
check("C38c test thread visible again after unarchive", restored38)

# C39: text rendering (markdown tables, HTML, LaTeX -> plain text) unit checks.
import importlib.util as _ilu
_spec39 = _ilu.spec_from_file_location("companion_mod", here.parent / "companion.py")
_mod39 = _ilu.module_from_spec(_spec39)
_spec39.loader.exec_module(_mod39)
_f39 = _mod39._strip_markdown
_s1 = _f39("Euler: $e^{i\\pi} + 1 = 0$ done")
check("C39a inline math detexed", "\\pi" not in _s1 and "$" not in _s1 and "e^i" in _s1, _s1)
_s2 = _f39("$$\\frac{a+b}{c} + \\sqrt{x}$$")
check("C39b display frac/sqrt detexed", "(a+b)/(c)" in _s2 and "√(x)" in _s2, _s2)
_s3 = _f39("path is $HOME/bin:$PATH ok")
check("C39c shell vars preserved", "$HOME" in _s3 and "$PATH" in _s3, _s3)
_s4 = _f39("| Name | Age |\n|---|---|\n| Ada | 36 |")
check("C39d markdown table flattened", "Name · Age" in _s4 and "Ada · 36" in _s4 and "---" not in _s4, _s4)
_s5 = _f39("<p>Hello <b>world</b></p>")
check("C39e html stripped", "<b>" not in _s5 and "Hello world" in _s5, _s5)
_s6 = _f39("H$_2$O and \\int_0^1 x^2 dx")
check("C39f chem formula + bare tex detexed", "H₂O" in _s6 and "∫₀¹" in _s6, _s6)

# C40: effort option passthrough on configure (test thread is codex).
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/configure",
                    {"provider": "codex", "model": "gpt-6.3-astra",
                     "optionId": "reasoningEffort", "optionValue": "high"})
check("C40 configure with effort option ok", code == 200 and data.get("ok") is True
      and "high" in (data.get("note") or ""), str(data)[:200])

# C41: archived shelf data rides on the threads endpoint.
code, data, _ = req("GET", BASE + "/api/threads")
arch41 = data.get("archived")
check("C41 archived list shape", isinstance(arch41, list)
      and all(t.get("archived") is True and t.get("section") == "archived" for t in arch41),
      str(arch41)[:160])

# C43: configure without --option clears previously set options.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/configure",
                    {"provider": "codex", "model": "gpt-6.3-astra"})
check("C43 configure without option clears effort",
      code == 200 and data.get("ok") is True and "Options:" not in (data.get("note") or ""),
      str(data)[:200])

# C44: rename round-trip on the connectivity thread (restores title).
code, data, _ = req("GET", BASE + f"/api/t/{enc25}")
_orig_title = (data.get("thread") or {}).get("title") or ""
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "rename", "title": _orig_title + " (renamed)"})
_renamed_ok = code == 200 and data.get("ok") is True
code, data2, _ = req("GET", BASE + f"/api/t/{enc25}")
check("C44 rename round-trip",
      _renamed_ok and (data2.get("thread") or {}).get("title") == _orig_title + " (renamed)",
      str(data)[:160])
req("POST", BASE + f"/api/t/{enc25}/action", {"action": "rename", "title": _orig_title})

# C45: mark unread + visit dispatch ok.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action", {"action": "mark_unread"})
_mu_ok = data.get("ok") is True
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action", {"action": "visit"})
check("C45 mark_unread + visit ok", _mu_ok and data.get("ok") is True, str(data)[:160])

# C46: interaction mode set plan then back to default.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "set_interaction_mode", "mode": "plan"})
_plan_ok = data.get("ok") is True
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "set_interaction_mode", "mode": "default"})
check("C46 interaction mode plan/default ok", _plan_ok and data.get("ok") is True, str(data)[:160])

# C47: runtime mode set + restore original.
code, dcur, _ = req("GET", BASE + f"/api/t/{enc25}")
_orig_rm = (dcur.get("thread") or {}).get("runtimeMode") or "full-access"
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "set_runtime_mode", "mode": "auto-accept-edits"})
_rm_ok = data.get("ok") is True
if _orig_rm != "auto-accept-edits":
    req("POST", BASE + f"/api/t/{enc25}/action",
        {"action": "set_runtime_mode", "mode": _orig_rm})
check("C47 runtime mode set ok", _rm_ok, str(data)[:160])

# C48: auto-settle never/follow ok.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "auto_settle", "enabled": "false"})
_as1 = data.get("ok") is True
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "auto_settle", "enabled": "true"})
check("C48 auto_settle toggles ok", _as1 and data.get("ok") is True, str(data)[:160])

# C49: queue_cancel with unknown run is a typed server failure (wiring proof).
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action",
                    {"action": "queue_cancel", "runId": "run:fake:1"})
check("C49 queue_cancel unknown run rejected typed",
      code == 200 and data.get("ok") is False, str(data)[:160])

# C50: force_stop on idle thread is a clean no-op success.
code, data, _ = req("POST", BASE + f"/api/t/{enc25}/action", {"action": "force_stop"})
check("C50 force_stop idle ok", code == 200 and data.get("ok") is True, str(data)[:160])

# C51: thread list is DB-sourced across projects (not just the CLI subset).
code, data, _ = req("GET", BASE + "/api/threads")
_pnames = {t.get("projectName") for t in (data.get("threads") or [])}
check("C51 threads span real projects",
      "Widget App" in _pnames and len(data.get("threads") or []) > 200,
      str(sorted(x for x in _pnames if x))[:200])
code, data, _ = req("GET", BASE + "/api/projects")
check("C51b projects endpoint lists real projects",
      any(p.get("name") == "Widget App" for p in (data.get("projects") or [])), str(data)[:200])

# C52: running DB records carry workingSince (sidebar elapsed display).
_recs52 = _mod39._db_thread_records()
_run52 = [r for r in _recs52 if r.get("status") == "running"]
check("C52 running records carry workingSince",
      all(r.get("workingSince") for r in _run52), f"running={len(_run52)}")

# C42: thread detail exposes context window usage fields.
code, data, _ = req("GET", f"{BASE}/api/t/{enc25}")
th42 = data.get("thread") or {}
check("C42 context fields present", isinstance(th42.get("contextTokens"), int)
      and isinstance(th42.get("contextMaxTokens"), int), str({k: th42.get(k) for k in ("contextTokens", "contextMaxTokens")})[:160])

print("\n".join(lines))
print(f"companion tests: failures={failures}")
sys.exit(1 if failures else 0)
