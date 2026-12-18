"""Read-only local smoke checks. Never submit prompts or change real threads."""
import argparse
import http.client
import json
import os
from pathlib import Path
from urllib.parse import quote

if __name__ != "__main__":
    import unittest
    raise unittest.SkipTest("Run the local smoke test explicitly")

parser = argparse.ArgumentParser()
parser.add_argument("--install", type=Path, default=Path(__file__).resolve().parents[1])
parser.add_argument("--port", type=int, default=int(os.getenv("KINDLE_COMPANION_PORT", "8765")))
args = parser.parse_args()
token = (args.install / "token.txt").read_text(encoding="utf8").strip()


def read(route):
    conn = http.client.HTTPConnection("127.0.0.1", args.port, timeout=35)
    try:
        conn.request("GET", "/api/" + route, headers={"Authorization": "Bearer " + token})
        reply = conn.getresponse()
        assert reply.status == 200, (route.split("/")[0], reply.status)
        return json.loads(reply.read())
    finally:
        conn.close()


assert "version" in read("sync")
threads = read("threads")["threads"]
assert isinstance(threads, list)
assert isinstance(read("projects")["projects"], list)
assert isinstance(read("usage/limits")["limits"], list)
for days in (1, 7, 30, 90, 0):
    assert isinstance(read("usage?days=" + str(days))["providers"], list)
models = read("models")["models"]
assert all(isinstance(m["optionDescriptors"], list) for m in models)
if threads:
    path = "t/" + quote(threads[0]["threadId"], safe="")
    assert "thread" in read(path)
    assert "thread" in read(path + "?brief=1")
    assert isinstance(read(path + "/live"), dict)
search = read("search?q=waterfall")
assert search["contentOk"] and isinstance(search["threadIds"], list)
print("PASS read-only API checks,", len(threads), "threads,", len(models),
      "models,", len(search["threadIds"]), "search matches")
