"""Run the Mac wizard with a fake login domain, T3 profile and Kindle volume."""
from pathlib import Path
import os
import plistlib
import shutil
import sys
import tempfile
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="Mac setup ") as tmp:
    base = Path(tmp)
    for name in ("installer.py", "companion.py", "mac_setup.py"):
        shutil.copy(root / name, base)
    shutil.copytree(root / "agentcompanion.koplugin", base / "agentcompanion.koplugin",
                    ignore=shutil.ignore_patterns("config.lua"))
    sys.path.insert(0, tmp)
    with patch.dict(os.environ, {"T3CODE_HOME": str(base / "profile")}):
        import installer as w
        import mac_setup as mac

    with patch.object(sys, "platform", "darwin"):
        exe, entry = w.pc.desktop_paths()
    assert entry is None and Path(exe) == base / "profile/bin/t3"
    with patch.object(w.pc, "T3_EXE", exe), patch.object(w.pc, "T3_BIN", entry), \
            patch.object(w.pc.subprocess, "Popen") as spawn:
        spawn.return_value.communicate.return_value = (b"{}", b"")
        spawn.return_value.returncode = 0
        w.pc.run_t3(["thread", "list"])
        assert spawn.call_args.args[0] == [exe, "thread", "list"]

    mac.PLIST = base / "Library/LaunchAgents/test.plist"
    volumes = base / "Volumes"
    reader = volumes / "My Kindle/koreader"
    reader.mkdir(parents=True)
    (reader / "reader.lua").touch()
    assert list(mac.readers(volumes)) == [reader]
    with patch.object(mac.subprocess, "run") as probe:
        probe.return_value.stdout = "inet 127.0.0.1\n inet 192.168.1.42 netmask 0xffffff00"
        assert mac.addresses(w.valid_address) == ["192.168.1.42"]
    with patch.object(mac.shutil, "which", return_value=str(base / "installer.py")), \
            patch.object(mac, "addresses", return_value=["100.64.0.7"]), patch.object(mac.subprocess, "run") as vpn:
        vpn.return_value.returncode = 0
        vpn.return_value.stdout = "100.64.0.7\n"
        assert mac.tailscale(w.tailnet_address) == ["100.64.0.7"]
    state = set()
    def ctl(action, *args):
        if action == "print":
            return bool(state)
        if action == "bootstrap":
            state.add(args[-1])
        elif action == "bootout":
            state.clear()
        else:
            raise AssertionError(action)
        return True

    Path(w.pc.STATE_DB).parent.mkdir(parents=True, exist_ok=True)
    Path(w.pc.STATE_DB).touch()
    old_mask = os.umask(0o077)
    try:
        with patch.object(w, "MAC", True), patch.object(w, "mac", mac, create=True), \
                patch.object(mac, "domain", return_value="gui/501"), patch.object(mac, "ctl", ctl), \
                patch.object(w, "desktop_ok", return_value=True), patch.object(w, "running", return_value=True), \
                patch.object(w, "check_session", return_value=True), patch.object(w, "companion_ok", return_value=True), \
                patch.object(w, "reader_roots", return_value=[reader]), patch.object(w, "ask", return_value=True), \
                patch.object(w, "lan_addresses", return_value=["192.168.1.42"]), patch.object(w, "vpn_addresses", return_value=[]), \
                patch.object(mac.time, "sleep"), patch("builtins.input", return_value=""), \
                patch.object(w, "firewall_ok", side_effect=AssertionError("Windows firewall accessed")):
            assert w.main("install") == 0
            key = w.TOKEN.read_text()
            assert key and key not in mac.PLIST.read_text()
            job = plistlib.loads(mac.PLIST.read_bytes())
            assert job["ProgramArguments"] == [sys.executable, str(base / "companion.py")]
            assert job["Umask"] == 0o077 and mac.loaded(base)
            assert w.main("check") == 0
            assert w.main("update") == 0 and w.TOKEN.read_text() == key
            try:
                mac.manage(base / "other", w.pc, True, w.companion_ok)
                raise AssertionError("unrelated agent removed")
            except RuntimeError:
                assert state
            assert w.main("uninstall") == 0 and not state and not mac.PLIST.exists()
            assert w.TOKEN.read_text() == key
    finally:
        os.umask(old_mask)
print("PASS Mac session launcher, login agent, USB, diagnostics, update, uninstall and ownership")
