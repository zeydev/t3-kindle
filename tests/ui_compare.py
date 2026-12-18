"""UI compare harness: T3 Code screenshot vs Kindle companion layout.

Captures the T3 Code window (background, via the cua-driver CLI), drives
the Kindle plugin over SSH (device_driver.py) to screenshot one thread
page/subpage at a time, pulls a structured widget-tree dump from the
plugin, and checks the Kindle layout against T3_SPEC below (metrics
measured from a T3 screenshot: body ~14.5px, heading ~1.3x semibold,
disc bullets with hanging indent, tight list spacing, roomy heading
margins). Writes report.json/report.md plus a side-by-side montage.png
into tests/ui-compare/<thread>_<timestamp>/ for visual review.

Loop: run -> read report/montage -> fix plugin -> rerun (same page and
subpages). No pixel diffing across devices: the structural spec is the
source of truth, the montage is for the human/agent eye.

Usage (Kindle awake, KOReader open, companion server up):
  uv run --with pillow python tests\\ui_compare.py --thread-id <id> [--page N]
      [--subpages 1,last] [--skip-t3 | --t3-shot t3.png]
  checks-only against a saved dump:
  uv run --with pillow python tests\\ui_compare.py --thread-id <id> \\
      --dump-file sub.dump.txt --shot sub.png
Exit 0 = no FAIL checks (WARN allowed), 1 = FAIL present.
"""
import argparse
import datetime
import json
import pathlib
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

# T3 layout spec, expressed in Kindle units (18pt body). Derived from
# the T3 Code thread screenshot (1455px-wide window capture):
# body 14.5px regular/leading ~1.55, heading ~19px semibold with
# ~1.2em top / ~0.6em bottom margin, ul disc + pl ~20px, li gap ~5px.
T3_SPEC = {
    "body_size": 18,
    "heading_size": 24,
    "bullet_gutter": 30,      # span + disc box + span at level 0
    "bullet_box": 22,
    "bullet_level_step": 26,  # extra indent per nesting level
    "li_gap": (4, 6),
    "block_gap": (11, 15),
    "heading_gap_before": (16, 20),
    "heading_gap_after": (8, 12),
}


def check(name, status, detail=""):
    return {"name": name, "status": status, "detail": detail}


# ---------- T3 capture via cua-driver CLI (background, no focus steal) ----------

def cua_exe():
    cand = pathlib.Path.home() / "AppData/Local/Programs/Cua/cua-driver/bin/cua-driver.exe"
    if cand.exists():
        return str(cand)
    return shutil.which("cua-driver")


def cua_call(exe, tool, args, screenshot_out=None, timeout=120):
    cmd = [exe, "call", tool, json.dumps(args)]
    if screenshot_out:
        cmd += ["--screenshot-out-file", str(screenshot_out)]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    out = r.stdout or ""
    i, j = out.find("{"), out.rfind("}")
    data = json.loads(out[i:j + 1]) if i >= 0 and j > i else {}
    return r.returncode, data, (r.stderr or "")[:300]


def capture_t3(out_png):
    """Screenshot the front T3 Code window. Returns (title, error)."""
    exe = cua_exe()
    if not exe:
        return None, "cua-driver CLI not found"
    rc, data, err = cua_call(exe, "list_windows", {"app": "T3 Code"})
    if rc != 0 or not data.get("windows"):
        subprocess.Popen([exe, "serve"], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(3)
        rc, data, err = cua_call(exe, "list_windows", {"app": "T3 Code"})
    if rc != 0 or not data.get("windows"):
        return None, f"list_windows failed: {err}"
    win = data["windows"][0]
    rc, state, err = cua_call(
        exe, "get_window_state",
        {"pid": win["pid"], "window_id": win["window_id"],
         "include_accessibility_tree": False},
        screenshot_out=out_png)
    if rc != 0 or not pathlib.Path(out_png).exists():
        return None, f"get_window_state failed: {err}"
    return state.get("window_title") or win.get("title") or "T3 Code", ""


# ---------- Kindle capture via device_driver ----------

def run_kindle_capture(ip, thread_id, page, subpage, out_dir):
    import device_driver as dd

    sub_label = "last" if subpage >= 999 else str(subpage)
    cmd = [sys.executable, str(HERE / "device_driver.py"), "--developer-build", "--action", "thread",
           "--thread-id", thread_id, "--ip", ip, "--uidump",
           "--subpage", str(subpage)]
    if page:
        cmd += ["--page", str(page)]
    r = subprocess.run(cmd, cwd=str(HERE), capture_output=True, text=True, timeout=420)
    tail = "\n".join(((r.stdout or "") + (r.stderr or "")).splitlines()[-6:])
    shot_src = HERE / "agent-shot.png"
    shot = out_dir / f"kindle_p{page or 0}_s{sub_label}.png"
    if shot_src.exists():
        shutil.copyfile(shot_src, shot)
    else:
        shot = None
    dump = out_dir / f"kindle_p{page or 0}_s{sub_label}.dump.txt"
    try:
        rr = dd.ssh(ip, f"cat {dd.DEV_SETTINGS}/autotest-result.txt 2>/dev/null", timeout=30)
        dump.write_text(rr.stdout or "", encoding="utf-8", errors="replace")
    except Exception as e:  # noqa: BLE001
        dump.write_text(f"(dump fetch failed: {e})", encoding="utf-8")
    return shot, dump, tail


# ---------- Dump parsing / tree ----------

def decode_dump_text(s):
    raw = bytearray()
    i = 0
    while i < len(s):
        if s[i] == "<" and i + 3 < len(s) + 1 and i + 3 <= len(s) - 1:
            hexpart = s[i + 1:i + 3]
            if re.fullmatch(r"[0-9A-F]{2}", hexpart):
                raw.append(int(hexpart, 16))
                i += 4
                continue
        raw.extend(s[i].encode("latin-1", "replace"))
        i += 1
    return raw.decode("utf-8", "replace")


class Node:
    __slots__ = ("depth", "kind", "fields", "children", "parent")

    def __init__(self, depth, kind, fields):
        self.depth = depth
        self.kind = kind
        self.fields = fields
        self.children = []
        self.parent = None

    def text(self):
        return self.fields.get("t", "")

    def num(self, key, default=None):
        try:
            return float(self.fields.get(key, ""))
        except (TypeError, ValueError):
            return default

    def descendants(self):
        yield self
        for c in self.children:
            yield from c.descendants()


def parse_dump(text):
    root = Node(-1, "ROOT", {})
    stack = [root]
    for line in text.splitlines():
        if not line.startswith("DUMP|"):
            continue
        parts = decode_dump_text(line).split("|")
        if len(parts) < 3:
            continue
        try:
            depth = int(parts[1])
        except ValueError:
            continue
        kind = parts[2]
        fields = {}
        for p in parts[3:]:
            if "=" in p:
                k, v = p.split("=", 1)
                fields[k] = v
        node = Node(depth, kind, fields)
        while stack and stack[-1].depth >= depth:
            stack.pop()
        if not stack:
            stack = [root]
        node.parent = stack[-1]
        stack[-1].children.append(node)
        stack.append(node)
    return root


def tb_texts(root):
    return [n for n in root.descendants() if n.kind == "TB"]


def has_glyph(node):
    return any(n.kind == "TB" and n.text() == "•" for n in node.descendants())


def body_size_of(tbs):
    """Most common textbox size = body text (device face sizes are
    scaled px: 18pt body dumps as ~38, 24pt heading as ~50)."""
    counts = {}
    for n in tbs:
        s = n.num("size")
        if s:
            counts[s] = counts.get(s, 0) + 1
    return max(counts, key=counts.get) if counts else T3_SPEC["body_size"]


def is_heading_tb(node, body_size):
    s = node.num("size") or 0
    return s > body_size * 1.02


def has_heading(node, body_size):
    return any(n.kind == "TB" and is_heading_tb(n, body_size)
               for n in node.descendants())


def row_text_tb(row):
    tbs = [c for c in row.children if c.kind == "TB"]
    return tbs[-1] if tbs else None


def structural_checks(root, shot_path):
    results = []
    tbs = tb_texts(root)
    content_w = max((n.num("w", 0) for n in tbs), default=0)

    # Screenshot sanity
    if shot_path and pathlib.Path(shot_path).exists():
        try:
            from PIL import Image, ImageStat
            im = Image.open(shot_path)
            stat = ImageStat.Stat(im.convert("L"))
            results.append(check(
                "screenshot nonblank", "PASS" if (stat.stddev[0] or 0) > 5 else "FAIL",
                f"{im.size[0]}x{im.size[1]} stddev={stat.stddev[0]:.1f}"))
            if im.size != (1236, 1648):
                results.append(check("screenshot dimensions", "WARN",
                                     f"got {im.size}, expected 1236x1648"))
        except Exception as e:  # noqa: BLE001
            results.append(check("screenshot nonblank", "WARN", f"PIL unavailable: {e}"))
    else:
        results.append(check("screenshot present", "WARN", "no kindle screenshot captured"))

    # Page label / context strip
    page_label = next((n.text() for n in tbs if re.search(r"Page \d+ of \d+", n.text())), None)
    results.append(check("page label", "PASS" if page_label else "WARN",
                         page_label or "no 'Page X of Y' textbox in dump"))
    ctx = next((n.text() for n in tbs if "Context" in n.text()), None)
    if not ctx:
        ctx = next((n.text() for n in tbs
                    if re.search(r"\d+% · [\d.]+[km]/", n.text())), None)
    if ctx:
        bad = re.search(r"\d{4,}k", ctx)
        results.append(check("context compact format", "FAIL" if bad else "PASS", ctx.strip()))
    else:
        results.append(check("context compact format", "WARN", "no Context textbox in dump"))

    body_size = body_size_of(tbs)

    # Bullet rows: glyph box + hanging text column. Prefer the named
    # HorizontalGroup ancestor; fall back to a structural match (an
    # ancestor group with 2+ direct spans and a wide direct textbox).
    bullet_fails, bullet_count = [], 0
    for n in tbs:
        if n.text() != "•":
            continue
        bullet_count += 1
        row, p = None, n.parent
        while p and p.kind != "ROOT":
            if p.kind == "GRP" and "Horizontal" in p.fields.get("name", ""):
                row = p
                break
            p = p.parent
        if row is None:
            p = n.parent
            while p and p.kind != "ROOT":
                if p.kind == "GRP":
                    spans = [c for c in p.children if c.kind == "SPAN"]
                    wide = [c for c in p.children if c.kind == "TB" and (c.num("w", 0) or 0) > 100]
                    if len(spans) >= 2 and wide:
                        row = p
                        break
                p = p.parent
        if row is None:
            bullet_fails.append("glyph without HorizontalGroup row")
            continue
        spans = [c.num("w", 0) for c in row.children if c.kind == "SPAN"]
        text_tb = row_text_tb(row)
        glyph_w = n.num("w", 0)
        if len(spans) < 2 or text_tb is None:
            bullet_fails.append(f"row spans={spans} text_tb={text_tb is not None}")
            continue
        gutter = spans[0] + glyph_w + spans[1]
        level, rem = divmod(spans[0] - 4, T3_SPEC["bullet_level_step"])
        if rem != 0 or not (0 <= level <= 3):
            bullet_fails.append(f"indent span {spans[0]} not 4+26*L")
        if glyph_w != T3_SPEC["bullet_box"]:
            bullet_fails.append(f"glyph box {glyph_w} != 22")
        if content_w and text_tb.num("w", 0) != content_w - gutter:
            bullet_fails.append(
                f"text width {text_tb.num('w')} != content {content_w} - gutter {gutter}")
    if bullet_count:
        results.append(check("bullet hanging indent", "FAIL" if bullet_fails else "PASS",
                             f"{bullet_count} bullets; " + "; ".join(bullet_fails[:3])))
    else:
        results.append(check("bullet hanging indent", "WARN", "no bullet glyphs on this subpage"))

    # Numbered rows: marker + text widths sum to content width
    num_count = 0
    for n in tbs:
        if re.fullmatch(r"\d+[.)]", n.text().strip()):
            num_count += 1
    results.append(check("numbered markers present", "PASS" if num_count else "WARN",
                         f"{num_count} numbered markers on this subpage"))

    # Headings: large size (relative to body), short text
    heads = [n for n in tbs if is_heading_tb(n, body_size)]
    head_bad = []
    for n in heads:
        plain = re.sub(r"[￱￲￳]", "", n.text())
        if len(plain.split()) > 12:
            head_bad.append(plain[:40])
    if heads:
        results.append(check("heading size/text", "FAIL" if head_bad else "PASS",
                             f"{len(heads)} headings larger than body ({body_size:g})"
                             + (f"; overlong: {head_bad[:2]}" if head_bad else "")))
    else:
        results.append(check("heading size/text", "WARN", "no heading-size textboxes"))

    # Block gaps inside the assistant group(s): direct group children
    # of the page group (parent of the page-label textbox, else the
    # shallowest group with many children).
    label_tb = next((n for n in tbs if re.search(r"Page \d+ of \d+", n.text())), None)
    page_vg = label_tb.parent if label_tb else None
    if page_vg is None:
        grps = [n for n in root.descendants() if n.kind == "GRP" and len(n.children) >= 6]
        page_vg = min(grps, key=lambda g: g.depth) if grps else None
    gap_fails, gap_count = [], 0
    if page_vg is not None:
        for av in [c for c in page_vg.children if c.kind == "GRP"]:
            if not (has_glyph(av) or has_heading(av, body_size)):
                continue
            kids = av.children
            for idx, c in enumerate(kids):
                if c.kind != "SPAN" or idx == 0 or idx + 1 >= len(kids):
                    continue
                if c.fields.get("dir") not in (None, "V"):
                    continue
                gap_count += 1
                w = c.num("w", 0)
                prev_has_h = has_heading(kids[idx - 1], body_size)
                next_has_h = has_heading(kids[idx + 1], body_size)
                both_bullets = has_glyph(kids[idx - 1]) and has_glyph(kids[idx + 1])
                if next_has_h and not prev_has_h:
                    lo, hi, label = *T3_SPEC["heading_gap_before"], "before-heading"
                elif prev_has_h and not next_has_h:
                    lo, hi, label = *T3_SPEC["heading_gap_after"], "after-heading"
                elif both_bullets:
                    lo, hi, label = *T3_SPEC["li_gap"], "li-li"
                else:
                    lo, hi, label = *T3_SPEC["block_gap"], "block"
                if not (lo <= w <= hi):
                    gap_fails.append(f"{label} gap {w:.0f} outside {lo}-{hi}")
    if gap_count:
        results.append(check("block gaps", "FAIL" if gap_fails else "PASS",
                             f"{gap_count} gaps; " + "; ".join(gap_fails[:3])))
    else:
        results.append(check("block gaps", "WARN", "no assistant block group found"))

    # Dash-start leftovers in assistant text (warn only: steps may legitimately start with '-')
    dash = [n.text()[:30] for n in tbs if n.text().startswith("- ")]
    results.append(check("no dash bullets", "WARN" if dash else "PASS",
                         f"{len(dash)} dash-start boxes" + (f": {dash[:2]}" if dash else "")))
    return results


# ---------- Montage ----------

def make_montage(t3_shot, kindle_shots, out_png):
    from PIL import Image, ImageDraw

    paths = ([("T3", t3_shot)] if t3_shot else []) + \
            [(f"Kindle {p.name}", p) for p in kindle_shots if p]
    if not paths:
        return None
    H = 1000
    imgs = []
    for label, p in paths:
        im = Image.open(p).convert("RGB")
        im = im.resize((max(1, int(im.width * H / im.height)), H), Image.LANCZOS)
        imgs.append((label, im))
    W = sum(im.width for _, im in imgs) + 20 * (len(imgs) + 1)
    canvas = Image.new("RGB", (W, H + 50), "white")
    draw = ImageDraw.Draw(canvas)
    x = 20
    for label, im in imgs:
        draw.text((x + 4, 8), label, fill="black")
        canvas.paste(im, (x, 40))
        x += im.width + 20
    canvas.save(out_png)
    return out_png


# ---------- Main ----------

def parse_subpages(spec):
    out = []
    for tok in spec.split(","):
        tok = tok.strip()
        if not tok:
            continue
        out.append(999 if tok == "last" else int(tok))
    return out or [999]


def main():
    ap = argparse.ArgumentParser(description="T3 vs Kindle UI compare harness")
    ap.add_argument("--thread-id", required=True)
    ap.add_argument("--page", type=int, default=0, help="turn page (0 = last)")
    ap.add_argument("--subpages", default="1,last")
    ap.add_argument("--ip")
    ap.add_argument("--skip-t3", action="store_true")
    ap.add_argument("--t3-shot", default="", help="reuse an existing T3 screenshot")
    ap.add_argument("--skip-kindle", action="store_true")
    ap.add_argument("--dump-file", default="", help="checks-only: parse this dump")
    ap.add_argument("--shot", default="", help="checks-only: kindle screenshot for the dump")
    ap.add_argument("--out", default=str(HERE / "ui-compare"))
    ap.add_argument("--developer-build", action="store_true",
                    help="Confirm the test Kindle runs a custom build with device hooks")
    args = ap.parse_args()
    if not (args.dump_file or args.skip_kindle) and not (args.ip and args.developer_build):
        ap.error("Device capture requires --ip and --developer-build")

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    safe = re.sub(r"[^A-Za-z0-9_-]", "_", args.thread_id)[:40]
    out_dir = pathlib.Path(args.out) / f"{safe}_{stamp}"
    out_dir.mkdir(parents=True, exist_ok=True)
    report = {"threadId": args.thread_id, "page": args.page or "last",
              "started": stamp, "t3": {}, "subpages": {}, "spec": T3_SPEC}

    t3_shot = None
    if args.t3_shot:
        t3_shot = pathlib.Path(args.t3_shot)
        report["t3"] = {"shot": str(t3_shot), "note": "reused"}
    elif not args.skip_t3:
        cand = out_dir / "t3.png"
        title, err = capture_t3(cand)
        if cand.exists():
            t3_shot = cand
            report["t3"] = {"shot": str(cand), "windowTitle": title}
        else:
            report["t3"] = {"error": err}
            print(f"T3 capture skipped: {err}")

    kindle_shots = []
    if args.dump_file:
        dump_text = pathlib.Path(args.dump_file).read_text(encoding="utf-8", errors="replace")
        root = parse_dump(dump_text)
        report["subpages"]["saved"] = {
            "checks": structural_checks(root, args.shot or None)}
        if args.shot:
            kindle_shots.append(pathlib.Path(args.shot))
    elif not args.skip_kindle:
        for sub in parse_subpages(args.subpages):
            shot, dump, tail = run_kindle_capture(
                args.ip, args.thread_id, args.page, sub, out_dir)
            label = "last" if sub >= 999 else str(sub)
            entry = {"driverTail": tail}
            if shot:
                kindle_shots.append(shot)
                entry["shot"] = str(shot)
            if dump.exists():
                entry["dump"] = str(dump)
                root = parse_dump(dump.read_text(encoding="utf-8", errors="replace"))
                entry["checks"] = structural_checks(root, shot)
            else:
                entry["checks"] = [check("dump present", "FAIL", "no dump file")]
            report["subpages"][label] = entry
            fails = [c for c in entry["checks"] if c["status"] == "FAIL"]
            print(f"subpage {label}: {len(entry['checks'])} checks, {len(fails)} FAIL")

    montage = make_montage(t3_shot, kindle_shots, out_dir / "montage.png") if not args.dump_file else None
    if montage:
        report["montage"] = str(montage)

    fails = warns = 0
    lines = [f"# UI compare: {args.thread_id}", "",
             f"- T3: {report['t3']}", f"- Started: {stamp}", ""]
    if montage:
        lines.append(f"- Montage: {montage}")
    for label, entry in report["subpages"].items():
        lines += [f"## Subpage {label}"]
        for c in entry.get("checks", []):
            fails += c["status"] == "FAIL"
            warns += c["status"] == "WARN"
            lines.append(f"- [{c['status']}] {c['name']}: {c['detail']}")
        lines.append("")
    report["summary"] = {"fail": fails, "warn": warns}
    (out_dir / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False),
                                          encoding="utf-8")
    (out_dir / "report.md").write_text("\n".join(lines), encoding="utf-8")
    print(f"report: {out_dir / 'report.md'}")
    print(f"summary: FAIL={fails} WARN={warns}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
