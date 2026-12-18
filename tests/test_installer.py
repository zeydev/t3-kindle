"""Exercise the guided installer with temporary files only."""
import contextlib
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="T3 Kindle test ") as tmp:
    base = Path(tmp)
    for file in ("companion.py", "installer.py", "mac_setup.py"):
        shutil.copy(root / file, base)
    shutil.copytree(root / "agentcompanion.koplugin", base / "agentcompanion.koplugin",
                    ignore=shutil.ignore_patterns("config.lua", "*.log"))
    sys.path.insert(0, tmp)
    with patch.dict(os.environ, {"T3CODE_HOME": str(base / "profile")}):
        import installer as w
    if w.MAC:
        raise SystemExit("Use tests/test_mac_setup.py for macOS.")

    assert not w.TOKEN.exists()
    assert w.valid_address("172.16.0.1")
    assert not any(w.valid_address(x) for x in ("8.8.8.8", "localhost", "127.0.0.1", '10.0.0.1"'))
    exe = base / "Custom T3" / "T3 Code.exe"
    (exe.parent / "resources").mkdir(parents=True)
    (exe.parent / "resources/server.asar").touch()
    exe.touch()
    launcher = base / "profile/bin/t3.cmd"
    launcher.parent.mkdir(parents=True)
    launcher.write_text(f'"{exe}" "{exe.parent}\\resources\\server.asar\\apps\\server\\dist\\bin.mjs" %*\n')
    with patch.dict(os.environ, {"T3CODE_DESKTOP_EXE": ""}):
        assert w.pc.desktop_paths()[0] == str(exe)
    with patch.dict(os.environ, {"T3CODE_DESKTOP_EXE": str(exe)}):
        assert w.pc.desktop_paths()[0] == str(exe)

    w.TOKEN.write_text("kindle-fixture-key")
    w.BEARER.write_text("old-session")
    with patch.object(w, "vpn_addresses", return_value=["100.64.0.8"]), patch.object(w, "ask", return_value=False):
        assert w.choose_connection() == "100.64.0.8"
        assert 'proxy = "http://127.0.0.1:1056"' in w.config("100.64.0.8")
    with patch.object(w, "vpn_addresses", return_value=[]), patch.object(w, "ask", return_value=False):
        try:
            w.choose_connection()
            raise AssertionError("LAN selected without consent")
        except w.SetupError:
            pass
    w.LISTEN.write_text("100.64.0.8")
    with patch.object(w.http.client, "HTTPConnection") as client:
        response = client.return_value.getresponse.return_value
        response.status = 200
        response.read.return_value = b'{"version":"1","deviceAddress":null}'
        assert not w.companion_ok()
        response.read.return_value = b'{"version":"1","deviceAddress":"100.64.0.8"}'
        assert w.companion_ok()
    session = "fake-session-do-not-print-this-value"
    result = SimpleNamespace(stdout=session + "\n", returncode=0)
    output = io.StringIO()
    with contextlib.redirect_stdout(output), patch.object(w, "ask", return_value=True), \
            patch.object(w.pc, "run_t3", return_value=result) as issue, \
            patch.object(w.pc, "_t3_ws_rpc", return_value=[]) as rpc:
        try:
            w.renew()
            raise AssertionError("bad session replaced a working session")
        except w.SetupError:
            pass
        assert w.BEARER.read_text() == "old-session" and not list(base.glob("*.tmp"))
        rpc.return_value = [[{"config": {"providers": []}}]]
        w.renew()
        assert w.BEARER.read_text() == session
        assert issue.call_args.args[0].count("--scope") == 3
        assert rpc.call_args.args[0] == "subscribeServerConfig"
    assert session not in output.getvalue()

    reader = base / "USB device/koreader"
    reader.mkdir(parents=True)
    (reader / "reader.lua").touch()
    parent = reader / "plugins"
    plugin = parent / w.PLUGIN
    cfg = plugin / "config.lua"
    (base / w.PLUGIN / "config.lua").write_text("unrelated-private-config")
    with patch.object(w, "desktop_ok", return_value=True), patch.object(w, "running", return_value=True), \
            patch.object(w.pc, "STATE_DB", str(exe)), patch.object(w, "check_session", return_value=True), \
            patch.object(w, "setup") as setup, patch.object(w, "companion_ok", return_value=True), \
            patch.object(w, "vpn_addresses", return_value=[]), patch.object(w, "firewall"), patch.object(w, "firewall_ok", return_value=True), \
            patch.object(w, "reader_roots", return_value=[reader]), patch.object(w, "ask", return_value=True), \
            patch.object(w, "lan_addresses", return_value=["192.168.1.42"]), patch("builtins.input", return_value=""):
        with patch.object(w, "firewall", side_effect=w.SetupError("cancelled")):
            try:
                w.main("install")
                raise AssertionError("unexpected setup after cancellation")
            except w.SetupError:
                assert w.LISTEN.read_text() == "100.64.0.8"
                setup.assert_not_called()
        assert w.main("install") == 0
        assert cfg.read_text() == w.config("192.168.1.42")
        assert not (plugin / "t3_bearer.txt").exists()
        assert w.diagnose() == 0
        cfg.write_text(w.config("10.0.0.2"))
        assert w.diagnose() == 1
        assert w.main("update") == 0
        setup.assert_called_with("-Restart")
        assert cfg.read_text() == w.config("192.168.1.42")
        cfg.write_text("return { proxy='custom', profile='test' }")
        (plugin / "main.lua").write_text("old code")
        with patch.object(shutil, "copyfile", side_effect=OSError("transfer interrupted")):
            try:
                w.install_plugin(parent, None)
                raise AssertionError("interrupted copy succeeded")
            except OSError:
                pass
        assert (plugin / "main.lua").read_text() == "old code"
        assert not list(parent.glob(".t3-stage-*"))
        assert w.main("update") == 0 and "custom" in cfg.read_text()
        assert (plugin / "main.lua").read_bytes() == (root / w.PLUGIN / "main.lua").read_bytes()
        w.install_plugin(base / "kindle-transfer", "192.168.1.42", manual=True)
        assert (base / "kindle-transfer" / w.PLUGIN / "config.lua").read_text() == w.config("192.168.1.42")
        w.uninstall()
        setup.assert_called_with("-Uninstall")
        assert not plugin.exists() and (next(parent.glob("agentcompanion.disabled-*")) / "config.lua").exists()
        assert w.TOKEN.exists() and w.BEARER.exists()
    print("PASS guided install, session validation, checks, LAN repair, rollback, update, portable transfer and removal")
