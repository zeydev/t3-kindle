> Developer builds only. Release builds ignore the device test flag. The harness and driver require --developer-build and a separate build that implements the test hook. Do not run the device driver against a personal setup.

# UI compare harness (T3 vs Kindle)

Repeatable loop for making the Kindle thread view match T3 Code layout.

## What it does

1. Screenshots the front T3 Code window in the background (cua-driver
   CLI, no focus steal, no clicks). Whatever thread is front in T3 is
   what gets captured: put the target thread on screen first.
2. Drives the Kindle plugin over SSH (`device_driver.py`) to a chosen
   thread turn page + subpage, grabs a framebuffer screenshot per
   subpage, and pulls a structured widget-tree dump (`DUMP|` lines)
   from the plugin autotest hook.
3. Checks the dump against the T3 layout spec in `ui_compare.py`
   (`T3_SPEC`): disc bullet gutter/column widths, heading size and
   length, block gaps (list items tight, headings roomy), compact
   context numbers (`212k/1m`, never `1000k`), page label, screenshot
   sanity.
4. Writes `tests/ui-compare/<thread>_<timestamp>/report.md`,
   `report.json`, `montage.png` (T3 + Kindle side by side), the Kindle
   screenshots, and the raw dumps.

There is no pixel diffing across devices. The structural spec is the
source of truth; the montage is for eyeballing with the agent.

## Run it

Prerequisites: Kindle awake with KOReader open, companion server up.

```
uv run --with pillow python tests\ui_compare.py --developer-build --ip <device-ip> --thread-id <id>
uv run --with pillow python tests\ui_compare.py --developer-build --ip <device-ip> --thread-id <id> --page 3 --subpages 1,2,last
uv run --with pillow python tests\ui_compare.py --developer-build --ip <device-ip> --thread-id <id> --subpages 1 --skip-t3
```

Each Kindle subpage costs one KOReader restart via the device driver
(roughly 1-2 minutes). `--subpages 1,last` is the usual pair.

Checks-only mode (no device, re-run compare logic on a saved dump):

```
uv run --with pillow python tests\ui_compare.py --skip-t3 --thread-id <id> --dump-file <subpage>.dump.txt --shot <subpage>.png
```

## Loop

1. Put the target thread front in T3 Code.
2. Run the harness.
3. Read `report.md` FAIL lines and look at `montage.png`.
4. Fix the plugin (`parse_md_blocks`, block emit, gaps in main.lua).
5. Push + rerun the same page/subpages until FAIL = 0 and the
   montage matches T3's spacing/bullets/headings closely.

T3 spec values live at the top of `ui_compare.py`. If T3 changes its
metrics, re-measure from a fresh T3 screenshot and update the spec
first, then the plugin.
