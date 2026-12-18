"""User-level macOS login service. No sudo or firewall changes."""
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

LABEL = "dev.zey.t3-kindle"
PLIST = Path.home() / "Library" / "LaunchAgents" / (LABEL + ".plist")


def addresses(valid):
    result = subprocess.run(["/sbin/ifconfig", "-a"], capture_output=True, text=True, timeout=10, check=True)
    return list(dict.fromkeys(ip for ip in re.findall(r"\binet ([0-9.]+)", result.stdout) if valid(ip)))


def tailscale(valid):
    cli = shutil.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    if not Path(cli).is_file():
        return []
    try:
        result = subprocess.run([cli, "ip", "-4"], capture_output=True, text=True, timeout=8)
        return [ip for ip in result.stdout.split() if valid(ip) and ip in addresses(valid)] if not result.returncode else []
    except (OSError, subprocess.TimeoutExpired):
        return []


def readers(volumes=Path("/Volumes")):
    for volume in volumes.iterdir():
        folder = volume / "koreader"
        if not volume.is_symlink() and not folder.is_symlink() and (folder / "reader.lua").is_file():
            yield folder


def domain():
    return f"gui/{os.getuid()}"


def ctl(*args):
    return subprocess.run(["/bin/launchctl", *args], capture_output=True, timeout=20).returncode == 0


def owned(root):
    if PLIST.is_symlink():
        return False
    try:
        info = plistlib.loads(PLIST.read_bytes())
        return info.get("Label") == LABEL and info.get("ProgramArguments", [])[1:] == [str(root / "companion.py")]
    except (OSError, ValueError, plistlib.InvalidFileException, AttributeError, TypeError):
        return False


def loaded(root):
    return owned(root) and ctl("print", domain() + "/" + LABEL)


def manage(root, pc, remove, ready):
    service = domain() + "/" + LABEL
    active = ctl("print", service)
    if (active or PLIST.exists() or PLIST.is_symlink()) and not owned(root):
        raise RuntimeError("A different login agent exists. Use the original installation folder.")
    if active and not ctl("bootout", service):
        raise RuntimeError("Could not stop the existing T3 Kindle login agent.")
    if remove:
        PLIST.unlink(missing_ok=True)
        return
    PLIST.parent.mkdir(parents=True, exist_ok=True)
    if not Path(pc.TOKEN_FILE).exists():
        pc.load_token()
    for filename in (pc.TOKEN_FILE, pc.T3_BEARER_FILE):
        if Path(filename).is_file() and not Path(filename).is_symlink():
            Path(filename).chmod(0o600)
    info = dict(Label=LABEL, ProgramArguments=[sys.executable, str(root / "companion.py")],
                WorkingDirectory=str(root), RunAtLoad=True, KeepAlive=True, ThrottleInterval=15,
                Umask=0o077, EnvironmentVariables={"T3CODE_HOME": pc.T3_HOME,
                                                  "KINDLE_COMPANION_PORT": str(pc.PORT)})
    with tempfile.NamedTemporaryFile(dir=PLIST.parent, delete=False) as f:
        temp = Path(f.name)
        plistlib.dump(info, f)
    temp.replace(PLIST)
    if not ctl("bootstrap", domain(), str(PLIST)):
        raise RuntimeError("Login agent failed to load. See docs/macos.md and retry Install.")
    for _ in range(20):
        time.sleep(0.5)
        if ready():
            print("[OK] Login agent started. Allow incoming connections only on your trusted network.")
            return
    raise RuntimeError("Companion did not start. Check the selected network and port, then retry Install.")
