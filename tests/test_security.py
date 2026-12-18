"""Loopback only. No live profile, configuration, actions or model calls."""
import contextlib
import http.client
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile
import threading

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    os.environ["T3CODE_HOME"] = tmp
    shutil.copy(root / "companion.py", tmp)
    sys.path.insert(0, tmp)
    import companion as c

    # The isolated import generates a fresh in-memory key.
    class Fixture(c.H):
        def api_sync(self):
            self.send_json({"ok": True})

        def api_search(self, q):
            raise RuntimeError("sensitive-exception")

    def check(method, path, status, token=None):
        client = http.client.HTTPConnection("127.0.0.1", srv.server_port, timeout=5)
        headers = {"Authorization": "Bearer " + token} if token else {}
        client.request(method, path, headers=headers)
        res = client.getresponse()
        assert res.status == status, (res.status, status)
        assert res.getheader("Cache-Control") == "no-store"
        assert res.getheader("Referrer-Policy") == "no-referrer"
        body = res.read()
        assert b"sensitive-exception" not in body and c.TOKEN.encode() not in body
        client.close()

    logs = io.StringIO()
    with contextlib.redirect_stderr(logs), c._CompanionServer(("127.0.0.1", 0), Fixture) as srv:
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            check("GET", "/api/sync", 200, c.TOKEN)
            check("GET", "/api/sync", 403)
            check("POST", "/api/threads", 403, "expired-token")
            check("GET", "/expired-token/api/sync", 403)
            check("GET", "/api/search?q=private-query", 500, c.TOKEN)
            remote = object.__new__(Fixture)
            remote.client_address = ("192.0.2.1", 1234)
            assert remote._route("/" + c.TOKEN + "/api/sync") == []
        finally:
            srv.shutdown()
            thread.join()
    for value in (c.TOKEN, "expired-token", "private-query", "sensitive-exception"):
        assert value not in logs.getvalue()
    assert "GET 200" in logs.getvalue()
    assert "autotest.lua" not in (root / "agentcompanion.koplugin/main.lua").read_text(encoding="utf8")
print("PASS authentication, remote URL rejection, errors, logs, headers and startup hook")
