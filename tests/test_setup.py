"""Isolated Windows setup and supervision checks. No firewall or Startup changes."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
if os.name != "nt":
    raise SystemExit("Run this test on Windows.")

with tempfile.TemporaryDirectory(prefix="Kindle setup ") as tmp:
    work = Path(tmp)
    for filename in ("setup.ps1", "companion-guard.ps1", "python-path.ps1"):
        shutil.copy(root / filename, work)
    # Test the actual double-click entry points with a harmless stub.
    shutil.copy(root / "wizard.ps1", work)
    (work / "installer.py").write_text("import sys; print('mode=' + sys.argv[1])")
    for launcher, mode in (("Install", "install"), ("Update", "update"),
                           ("Uninstall", "uninstall"), ("Check-Setup", "check"),
                           ("Renew-Session", "renew")):
        shutil.copy(root / (launcher + ".cmd"), work)
        result = subprocess.run(["cmd.exe", "/d", "/c", ".\\" + launcher + ".cmd"], cwd=work,
                                input=b"\r\n", capture_output=True, timeout=35)
        assert result.returncode == 0 and ("mode=" + mode).encode() in result.stdout, (launcher, result.stderr[:200])
    print("PASS all five CMD launchers in a spaced path")
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    port = str(listener.getsockname()[1])
    env = {**os.environ, "KINDLE_COMPANION_PORT": port}

    def launch(shell, script, *args):
        return subprocess.Popen([shell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy",
                                 "Bypass", "-File", str(work / script), *args],
                                cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                creationflags=subprocess.CREATE_NO_WINDOW)

    for shell in ("powershell.exe", "pwsh.exe"):
        if not shutil.which(shell):
            continue
        for _ in range(2):
            proc = launch(shell, "setup.ps1", "-ConfigOnly")
            out, err = proc.communicate(timeout=35)
            assert proc.returncode == 0, err[:300]
            token = (work / "token.txt").read_text().strip()
            if _ == 0:
                original = token
            assert len(token) == 32 and token == original
            lines = [line for line in out.decode("ascii", "replace").splitlines()
                     if line.startswith("return {")]
            assert len(lines) == 2
            assert all(f':{port}/{token}"' in line and " + " not in line for line in lines)
            assert 'proxy = "http://127.0.0.1:1056"' in lines[1]
        print("PASS", shell, "fresh config, rerun, LAN and proxy syntax")
    (work / "listen-ip.txt").write_text("100.64.0.8")
    out, err = launch("powershell.exe", "setup.ps1", "-ConfigOnly").communicate(timeout=30)
    assert b'100.64.0.8' in out and b'proxy = "http://127.0.0.1:1056"' in out
    (work / "companion.py").write_text(
        "from pathlib import Path\nwith Path('launches').open('a') as f: f.write('ok\\n')\n")
    first = launch("powershell.exe", "companion-guard.ps1")
    try:
        def wait_for(predicate):
            deadline = time.monotonic() + 16
            while time.monotonic() < deadline:
                if first.poll() is not None:
                    raise AssertionError(first.stderr.read()[:400])
                if predicate():
                    return
                time.sleep(.2)
            raise AssertionError("Timed out waiting for fixture guard")

        log = work / "companion-guard.log"
        wait_for(lambda: log.exists() and "Waiting" in log.read_text())
        other = launch("powershell.exe", "companion-guard.ps1")
        _, err = other.communicate(timeout=6)
        assert other.returncode == 0, err[:300]
        assert not (work / "launches").exists()
        listener.close()
        wait_for(lambda: (work / "launches").exists() and len((work / "launches").read_text().splitlines()) >= 2)
        wait_for(lambda: log.read_text().count("exited") >= 2)
        (work / "companion-stop.flag").write_text("stop")
        assert first.wait(timeout=8) == 0
        print("PASS exclusive supervisor, occupied port, spaced path and child restart")
    finally:
        listener.close()
        if first.poll() is None:
            first.terminate()
        first.wait(timeout=5)


    # Run the real PowerShell lifecycle against a temporary Startup location,
    # a loopback-only fixture and a unique port. No T3 or firewall operations.
    startup = work / "fake startup"
    startup.mkdir()
    script = (work / "setup.ps1").read_text()
    startup_location = "[Environment]::GetFolderPath('Startup')"
    assert script.count(startup_location) == 1
    script = script.replace(startup_location, "(Join-Path $wd 'fake startup')")
    assert "add-firewall.ps1" in script
    script = script.replace("& (Join-Path $wd 'add-firewall.ps1')", "throw 'no firewall in tests'")
    assert "& (Join-Path $wd 'add-firewall.ps1')" not in script
    (work / "setup.ps1").write_text(script)
    (work / "companion-guard-startup.vbs").write_text("'test")
    (work / "companion.py").write_text("""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import os
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        assert self.path == '/api/sync'
        assert self.headers['Authorization'] == 'Bearer ' + Path('token.txt').read_text().strip()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"version":"fixture","deviceAddress":"100.64.0.8"}')
HTTPServer(('127.0.0.1',int(os.environ['KINDLE_COMPANION_PORT'])),Handler).serve_forever()
""")
    shortcut = startup / "T3 Kindle Companion.lnk"
    def run_setup(*args):
        proc = launch("powershell.exe", "setup.ps1", "-Guided", *args)
        out, err = proc.communicate(timeout=55)
        assert proc.returncode == 0, err[:300]
        assert original.encode() not in out
        return out

    try:
        assert b"Companion responded" in run_setup()
        assert shortcut.is_file()
        assert b"Companion responded" in run_setup("-Restart")
        assert shortcut.is_file()
        run_setup("-Uninstall")
        assert not shortcut.exists() and (work / "token.txt").read_text().strip() == original
        print("PASS private Startup fixture, guided setup, guard restart and uninstall")
    finally:
        (work / "companion-stop.flag").write_text("stop")
