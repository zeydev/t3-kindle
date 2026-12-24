"""Device autotest driver.

Writes an autotest flag for the plugin, restarts KOReader over SSH,
waits for the result marker, grabs a framebuffer screenshot, and
diffs crash.log for new tracebacks. Run under: uv run --with pillow python device_driver.py ...
"""
import argparse
import os
import re
import tempfile
import uuid
import pathlib
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
KEY = pathlib.Path(os.environ.get("T3_KINDLE_SSH_KEY", pathlib.Path.home() / ".ssh" / "id_kindle_pw5"))
DEV_SETTINGS = "/mnt/us/koreader/settings/agentcompanion"
FB_W, FB_H, FB_STRIDE = 1236, 1648, 1248

SSH_OPTS = [
    "-i", str(KEY), "-p", "2222",
    "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
    "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
    "-o", "HostKeyAlgorithms=+ssh-rsa",
    "-o", "StrictHostKeyChecking=accept-new",
    "-o", "ConnectTimeout=15",
]


def ssh(ip, remote, timeout=60):
    return subprocess.run(
        ["ssh", *SSH_OPTS, f"root@{ip}", remote],
        capture_output=True, text=True, timeout=timeout,
    )


SCP_OPTS = [
    "-i", str(KEY), "-P", "2222",
    "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
    "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
    "-o", "HostKeyAlgorithms=+ssh-rsa",
    "-o", "StrictHostKeyChecking=accept-new",
    "-o", "ConnectTimeout=15",
]


def scp(ip, local, remote, timeout=120, download=False):
    args = ["scp", "-O", *SCP_OPTS]
    if download:
        args += [f"root@{ip}:{remote}", str(local)]
    else:
        args += [str(local), f"root@{ip}:{remote}"]
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout)


def screenshot(ip, out_png):
    from PIL import Image
    remote = "/tmp/preview-" + uuid.uuid4().hex
    with tempfile.TemporaryDirectory() as tmp:
        local = pathlib.Path(tmp) / "shot"
        try:
            cmd = f"/usr/sbin/screenshot -f {remote}.png"
            if ssh(ip, cmd).returncode == 0 and scp(ip, local, remote+".png", download=True).returncode == 0:
                try:
                    with Image.open(local) as image:
                        image.load()
                        if image.convert("L").getextrema()[0] != image.convert("L").getextrema()[1]:
                            image.save(out_png)
                            return True, str(out_png)
                except OSError:
                    pass
            cmd = f"dd if=/dev/fb0 of={remote}.raw bs={FB_STRIDE} count={FB_H} 2>/dev/null"
            if ssh(ip, cmd).returncode or scp(ip, local, remote+".raw", download=True).returncode:
                return False, "Framebuffer unavailable"
            raw = local.read_bytes()
            if len(raw) != FB_STRIDE * FB_H:
                return False, "Incomplete framebuffer"
            image = Image.frombytes("L", (FB_W, FB_H), raw, "raw", "L", FB_STRIDE)
            if image.getextrema()[0] == image.getextrema()[1]:
                return False, "Blank framebuffer"
            image.save(out_png)
            return True, str(out_png)
        finally:
            ssh(ip, f"rm -f {remote}.png {remote}.raw")


def restart(ip):
    def readers():
        result = ssh(ip, "ps -eo pid,ppid,args")
        result.check_returncode()
        return [(pid, parent) for pid, parent in re.findall(
            r"^ *([0-9]+) +([0-9]+) +[.]/luajit [.]/reader[.]lua *$", result.stdout, re.M)]
    processes = readers()
    children = {pid for pid, _ in processes}
    mains = [pid for pid, parent in processes if parent not in children]
    if mains:
        ssh(ip, "kill -TERM " + " ".join(mains)).check_returncode()
        for _ in range(10):
            time.sleep(2)
            if not readers():
                break
        else:
            raise RuntimeError("KOReader is still running. Refusing duplicate launch.")
        time.sleep(6)
    if readers():
        raise RuntimeError("KOReader already relaunched")
    ssh(ip, f"setsid sh /mnt/us/documents/KOReader.sh </dev/null >{DEV_SETTINGS}/launch.log 2>&1 &").check_returncode()


def capture_links(ip, tid, output):
    """Load a one-shot developer build. Never enable test flags in release code."""
    if not re.fullmatch(r"[a-zA-Z0-9:_.-]+", tid):
        raise ValueError("Invalid thread ID")
    remote = "/mnt/us/koreader/plugins/agentcompanion.koplugin/main.lua"
    source = HERE.parent / "agentcompanion.koplugin" / "main.lua"
    marker = "/tmp/links-" + uuid.uuid4().hex
    hook = """
    UIManager:scheduleIn(6, function()
        self:showThread("THREAD_ID", nil, nil, true)
        UIManager:scheduleIn(3, function()
            local file
            local function visit(w)
                if type(w) ~= "table" then return end
                if w.fileLink and w.dimen and w.dimen.y > 0 then
                    local g = w.dimen
                    file:write(math.floor(g.x+g.w/2), " ", math.floor(g.y+g.h/2), string.char(10))
                end
                for _, child in ipairs(w) do visit(child) end
            end
            local top = self:_topWidget()
            if top and top == self._lastThreadWidget then
                file = assert(io.open("MARKER", "w"))
                visit(top)
                file:close()
            end
        end)
    end)
""".replace("THREAD_ID", tid).replace("MARKER", marker)
    anchor = "    self:onDispatcherRegisterActions()"
    code = source.read_text(encoding="utf-8")
    assert code.count(anchor) == 1
    with tempfile.TemporaryDirectory() as directory:
        build = pathlib.Path(directory) / "main.lua"
        build.write_text(code.replace(anchor, anchor+hook), encoding="utf-8")
        try:
            scp(ip, build, remote).check_returncode()
            restart(ip)
            for _ in range(18):
                time.sleep(3)
                coords = ssh(ip, f"cat {marker}").stdout.strip()
                if coords:
                    print("Visible link centers", coords)
                    return screenshot(ip, output)[0]
            return False
        finally:
            scp(ip, source, remote).check_returncode()
            ssh(ip, f"rm -f {marker}")


def main():
    if "--developer-build" not in sys.argv:
        raise SystemExit("Only for custom builds with a test hook. Release plugins ignore test flags.")
    sys.argv.remove("--developer-build")
    ap = argparse.ArgumentParser()
    ap.add_argument("--ip", required=True)
    ap.add_argument("--capture-links", type=pathlib.Path)
    ap.add_argument("--action", default="thread", choices=["modeloptions", "search", "icons", "list", "thread", "send", "sidebaropen", "threadclose", "listnext", "usage", "lagprobe"])
    ap.add_argument("--thread-id", default="")
    ap.add_argument("--text", default="autotest hello from device")
    ap.add_argument("--page", type=int, default=0)
    ap.add_argument("--subpage", type=int, default=0,
                    help="thread subpage index (1-based; 999 = last); 0 = default last")
    ap.add_argument("--uidump", action="store_true",
                    help="log a structured widget-tree dump (DUMP lines) to the result file")
    ap.add_argument("--topmenu", action="store_true",
                    help="after opening the thread, simulate the top-edge swipe-down (KOReader menu)")
    ap.add_argument("--modeltap", action="store_true",
                    help="after opening the thread, press the model button and time the menu open")
    ap.add_argument("--profile", action="store_true",
                    help="log PROF timings (build_descriptors/partition/render) in the result file")
    ap.add_argument("--limits", action="store_true",
                    help="usage action: open straight on the Limits tab")
    ap.add_argument("--no-restart", action="store_true", help="flag only; you reopen KOReader manually")
    ap.add_argument("--keep-flag", action="store_true")
    args = ap.parse_args()
    if args.capture_links:
        return 0 if capture_links(args.ip, args.thread_id, args.capture_links) else 1
    if args.action in ("thread", "threadclose", "send", "lagprobe") and not args.thread_id:
        ap.error("--thread-id is required for this action. Use a disposable thread for send or lagprobe.")

    print("[1/7] probe SSH")
    try:
        r = ssh(args.ip, "echo probe-ok", timeout=25)
    except subprocess.TimeoutExpired:
        print("FAIL: Kindle unreachable (asleep or KOReader closed). Wake it, open KOReader, rerun.")
        return 2
    if "probe-ok" not in r.stdout:
        print(f"FAIL: SSH probe failed: {r.stderr.strip()[:200]}")
        print("Wake the Kindle and open KOReader, then rerun.")
        return 2

    print("[2/7] crash.log baseline")
    r = ssh(args.ip, "wc -l < /mnt/us/koreader/crash.log")
    try:
        baseline = int(r.stdout.strip())
    except ValueError:
        baseline = 0
    print(f"baseline lines: {baseline}")

    print("[3/7] write autotest flag")
    page_part = f', page = {args.page}' if args.page else ""
    subpage_part = f', subpage = {args.subpage}' if getattr(args, "subpage", 0) else ""
    uidump_part = ', uidump = true' if getattr(args, "uidump", False) else ""
    if getattr(args, "topmenu", False):
        uidump_part += ', topmenu = true'
    if getattr(args, "modeltap", False):
        uidump_part += ', modeltap = true'
    if getattr(args, "limits", False):
        uidump_part += ', limits = true'
    if getattr(args, "profile", False):
        uidump_part += ', profile = true'
    lua = (
        f'return {{ action = "{args.action}", '
        f'threadId = "{args.thread_id}", '
        f'text = "{args.text}"{page_part}{subpage_part}{uidump_part} }}'
    )
    flag_tmp = HERE / "autotest-flag.lua"
    flag_tmp.write_text(lua, encoding="utf-8")
    ssh(args.ip, f"mkdir -p {DEV_SETTINGS}")
    r = scp(args.ip, flag_tmp, f"{DEV_SETTINGS}/autotest.lua")
    ssh(args.ip, f"rm -f {DEV_SETTINGS}/autotest-result.txt")
    if r.returncode != 0:
        print(f"FAIL: flag upload: {r.stderr.strip()[:200]}")
        return 1

    if not args.no_restart:
        print("[4/7] restart KOReader over SSH")
        restart(args.ip)
    else:
        print("[4/7] --no-restart: reopen KOReader manually now")
        print("waiting up to 180s for result marker...")

    print("[5/7] wait for autotest result")
    result = ""
    wait_s = 900 if args.action == "lagprobe" else (180 if args.no_restart else 90)
    deadline = time.time() + wait_s
    while time.time() < deadline:
        time.sleep(3)
        r = ssh(args.ip, f"cat {DEV_SETTINGS}/autotest-result.txt 2>/dev/null", timeout=20)
        result = r.stdout or ""
        if "\ndone\n" in "\n" + result:
            break
    print("result file:")
    print("received" if result else "(empty)")
    got_done = "done" in result

    print("[6/7] screenshot")
    time.sleep(2)
    shot = HERE / "agent-shot.png"
    ok, info = screenshot(args.ip, shot)
    print(f"screenshot: {info if ok else 'FAILED ' + info[:200]}")

    print("[7/7] crash.log diff")
    crashed = False
    if baseline:
        r = ssh(args.ip, f"sed -n '{baseline + 1},$p' /mnt/us/koreader/crash.log")
        new_lines = r.stdout or ""
        hits = [ln for ln in new_lines.splitlines()
                if "traceback" in ln.lower() or "./luajit:" in ln]
        if hits:
            crashed = True
            print("NEW CRASH LINES:")
            for ln in new_lines.splitlines()[-20:]:
                print(" ", ln)
        else:
            print(f"no new crash lines ({len(new_lines.splitlines())} new log lines)")

    if not args.keep_flag:
        ssh(args.ip, f"rm -f {DEV_SETTINGS}/autotest.lua")

    probes_ok = args.action != "search" or "searchprobe ok=true" in result
    if args.action == "modeloptions":
        probes_ok = "optionsprobe ok=true" in result
    if args.action in ("thread", "sidebaropen") and got_done and "scrollprobe ok=true" not in result:
        probes_ok = False
    if args.action == "threadclose" and got_done and (
        "close-pressed=true" not in result or "scrollprobe ok=true" not in result
    ):
        probes_ok = False
    if args.action == "send" and got_done and "send-pressed=true" not in result:
        probes_ok = False
    if args.action == "listnext" and got_done and "next-pressed=true" not in result:
        probes_ok = False

    verdict = got_done and probes_ok and not crashed and ok
    print(f"VERDICT: {'PASS' if verdict else 'FAIL'} (done={got_done} probes_ok={probes_ok} crashed={crashed} shot={ok})")
    print(f"screenshot: {shot}")
    return 0 if verdict else 1


if __name__ == "__main__":
    sys.exit(main())
