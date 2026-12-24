"""One sandboxed, offline Chromium viewport. No listening socket or file URLs."""
from bisect import bisect_right
import base64
import io
import json
import subprocess
import sys
import os
import re
import threading
from urllib.parse import unquote, urlsplit

from file_preview import open_photo, resolve_preview_file, validate_svg

_ORIGIN = "https://kindle.invalid"
_PREFIX = _ORIGIN + "/site/"
_WIDTH, _HEIGHT = 600, 720
_SLOT = threading.BoundedSemaphore(1)
_POLICY = ("default-src 'none'; script-src 'none'; style-src 'self' 'unsafe-inline'; "
           "img-src 'self'; font-src 'self'; base-uri 'none'; form-action 'none'; "
           "frame-ancestors 'none'; sandbox allow-same-origin")
_EMBEDDED = re.compile(rb"data:image/(?:png|jpe?g|gif|webp);base64,([a-zA-Z0-9+/=]+)", re.I)


def _relative(url):
    if not url.startswith(_PREFIX):
        return None
    name = unquote(urlsplit(url).path[len("/site/"):])
    if (not name or len(name) > 1024 or any(c in name for c in "\\:%\x00")
            or any(part in ("", ".", "..") for part in name.split("/"))):
        return None
    return name


class Resources:
    """Only serve passive assets below the authorized document directory."""
    def __init__(self, path, data, local):
        self.directory = os.path.dirname(path)
        self.local = local
        self.remaining = 16 * 1024 * 1024
        self.pixels = 36000000
        self.requests = 0
        self.embedded = {}
        self.document = _EMBEDDED.sub(self.embed, data)
        # Keep standards mode and freeze layout across independent page renders.
        style = (b"<style>* {scroll-behavior:auto!important;scroll-snap-type:none!important;"
                 b"animation:none!important;transition:none!important}</style>")
        self.document = re.sub(rb"^(\s*(?:<!doctype[^>]*>)?)", lambda m: m[1] + style,
                               self.document.removeprefix(b"\xef\xbb\xbf"), count=1, flags=re.I)
        self.opened = False

    def embed(self, match):
        if len(self.embedded) >= 64:
            return b""
        key = "embedded/" + str(len(self.embedded))
        self.embedded[key] = match[1]
        return (_PREFIX + key).encode()

    def asset(self, url, kind):
        media_type = None
        from PIL import Image
        name = _relative(url)
        if not name or self.requests >= 96:
            raise ValueError
        self.requests += 1
        if kind == "image" and name in self.embedded:
            data = base64.b64decode(self.embedded[name], validate=True)
        else:
            if not self.local:
                raise ValueError
            item = resolve_preview_file(name, [self.directory])
            media_type = item.media_type
            ext = os.path.splitext(item.path)[1].lower()
            if not ((kind == "image" and item.kind in ("image", "svg"))
                    or (kind == "stylesheet" and ext == ".css")
                    or (kind == "font" and ext in (".woff", ".woff2"))):
                raise ValueError
            if item.size > self.remaining:
                raise ValueError
            with open(item.path, "rb") as f:
                data = f.read(item.size)
            self.remaining -= len(data)
            if kind == "stylesheet":
                return "text/css", data
            if kind == "font":
                return "font/" + ext[1:], data
            if item.kind == "svg":
                # Rasterize separately to keep transparency without handing
                # a second active document to the browser.
                import pymupdf
                validate_svg(data)
                with pymupdf.open(stream=data, filetype="svg") as doc:
                    page = doc[0]
                    width, height = page.rect.width, page.rect.height
                    if not 0 < width <= 4096 or not 0 < height <= 4096 or width*height > 12000000:
                        raise ValueError
                    pix = page.get_pixmap(alpha=True)
                    self.pixels -= pix.width * pix.height
                    if self.pixels < 0:
                        raise ValueError
                    return "image/png", pix.tobytes("png")
        from PIL import ImageOps
        with open_photo(data, media_type) as image:
            pixels = image.width * image.height
            if pixels > self.pixels:
                raise ValueError
            self.pixels -= pixels
            # Re-encode the first frame so the browser never parses animated data.
            buf = io.BytesIO()
            ImageOps.exif_transpose(image).convert("RGBA").save(buf, "PNG", compress_level=1)
            return "image/png", buf.getvalue()

    def route(self, route):
        req = route.request
        if not self.opened and req.url == _PREFIX + "document" and req.resource_type == "document":
            self.opened = True
            return route.fulfill(body=self.document, content_type="text/html; charset=utf-8",
                                 headers={"Content-Security-Policy": _POLICY,
                                          "X-DNS-Prefetch-Control": "off"})
        try:
            mime, data = self.asset(req.url, req.resource_type)
        except Exception:
            return route.abort()
        return route.fulfill(body=data, content_type=mime)


# These fixed layout operations run via the automation API. No site-provided
# code, selector or URL is evaluated as JavaScript.
_LAYOUT = """async () => {
    const all = document.querySelectorAll('*');
    if (all.length > 15000) throw Error('Layout too large');
    for (const e of document.querySelectorAll('details')) {
        e.removeAttribute('name');
        e.open = true;
    }
    for (const img of document.images) img.loading = 'eager';
    // A JS carousel can leave every absolute slide at the same center.
    // Only offset explicitly numbered siblings that actually overlap.
    const visited = new Set();
    for (const active of document.querySelectorAll('[data-slot="0"]')) {
        if (visited.has(active.parentElement)) continue;
        visited.add(active.parentElement);
        if (getComputedStyle(active).position !== 'absolute') continue;
        const base = active.getBoundingClientRect();
        if (!base.width || !base.height) continue;
        for (const slide of active.parentElement.children) {
            const slot = Number(slide.getAttribute('data-slot'));
            if (!Number.isInteger(slot) || !slot || Math.abs(slot) > 10 ||
                getComputedStyle(slide).position !== 'absolute') continue;
            const r = slide.getBoundingClientRect();
            if (Math.abs(r.x + r.width/2 - base.x - base.width/2) < 1 &&
                Math.abs(r.y + r.height/2 - base.y - base.height/2) < 1)
                slide.style.translate = (slot * (base.width + 16)) + 'px';
        }
    }
    await Promise.all(Array.from(document.images, async img => {
        try {
            await img.decode();
        } catch {
            // An offline picture or srcset can select a missing higher-density
            // variant even when the original src is available in the project.
            const picture = img.closest('picture');
            if (img.src.startsWith('https://kindle.invalid/site/') && (img.srcset || picture)) {
                if (picture) {
                    for (const source of picture.querySelectorAll('source')) source.remove();
                }
                img.removeAttribute('srcset');
                try {
                    await img.decode();
                    return;
                } catch { /* Missing original. Keep the accessible label. */ }
            }
            img.replaceWith(document.createTextNode(img.alt));
        }
    }));
    await document.fonts.ready;
    // Some mockups rely on a ResizeObserver to fit a fixed-size illustration
    // into a responsive frame. Only correct uniform, top-left scaled artwork
    // when both edges overflow and the aspect ratios agree.
    for (const frame of document.querySelectorAll('[role="img"]')) {
        const art = frame.firstElementChild;
        if (!art || frame.childElementCount !== 1 || !frame.clientWidth || !frame.clientHeight) continue;
        const css = getComputedStyle(art);
        if (css.position !== 'absolute' || css.transform === 'none' ||
            css.transformOrigin !== '0px 0px' || getComputedStyle(frame).overflow !== 'hidden') continue;
        const m = new DOMMatrixReadOnly(css.transform);
        if (!m.is2D || m.a !== m.d || m.b || m.c || m.e || m.f) continue;
        const sx = frame.clientWidth / art.offsetWidth, sy = frame.clientHeight / art.offsetHeight;
        const fit = Math.max(sx, sy);
        if (fit > 0 && fit < m.a && Math.min(sx, sy) >= fit * 0.98)
            art.style.setProperty('transform', 'scale(' + fit + ')', 'important');
    }
    const ranges = [];
    function protect(rect, weight) {
        if (rect.width && rect.height && rect.height <= 820)
            ranges.push([Math.round(rect.top), Math.round(rect.bottom), weight]);
    }
    for (const e of all) {
        if (e.matches('figure,img,svg,table,tr,details,form,h1,h2,h3,h4,pre,blockquote'))
            protect(e.getBoundingClientRect(), 12);
        else if (e.matches('article,section,footer,li,p') ||
                 (e.tagName === 'DIV' && e.firstElementChild?.matches('h1,h2,h3,h4')))
            protect(e.getBoundingClientRect(), 4);
    }
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    const range = document.createRange();
    while (walker.nextNode() && ranges.length < 30000) {
        if (!walker.currentNode.textContent.trim()) continue;
        range.selectNodeContents(walker.currentNode);
        for (const rect of range.getClientRects()) {
            if (ranges.length >= 30000) break;
            protect(rect, 100);
        }
    }
    return [document.documentElement.scrollHeight, ranges];
}"""


def _page_edges(height, ranges):
    """Choose nearby breaks in whitespace, keeping text and figures intact."""
    if height <= _HEIGHT:
        return [0, _HEIGHT]
    if height > 84000:
        raise ValueError("Website exceeds page limit")
    # Score breaks at CSS pixel boundaries. Use range differences to avoid a scan
    # of the entire DOM for each possible page break.
    cost = [0] * (height + 2)
    def penalize(top, bottom, weight):
        start = max(0, top + 1)
        end = min(len(cost)-1, bottom)
        if start < end:
            cost[start] += weight
            cost[end] -= weight

    for top, bottom, weight in ranges:
        penalize(top, bottom, weight)
        if weight > 4:
            # Prefer some breathing room, but allow a break exactly between
            # adjacent blocks instead of splitting the next section.
            penalize(top - 6, bottom + 6, 0.25)
    for i in range(1, len(cost)):
        cost[i] += cost[i-1]
    edges = [0]
    while height - edges[-1] > 840:
        start = edges[-1]
        def score(y):
            # Avoid tiny trailing pages and prefer the native screen ratio.
            return (cost[y] + ((y - start - _HEIGHT) / 200) ** 2
                    + (max(0, 420 - (height - y)) / 160) ** 2)
        edges.append(min(range(start + 320, start + 841), key=score))
        if len(edges) > 100:
            raise ValueError("Website exceeds page limit")
    return edges + [height]

def _render(path, data, page, local):
    from PIL import Image
    from playwright.sync_api import sync_playwright
    resources = Resources(path, data, local)
    with sync_playwright() as p:
        browser = p.chromium.launch(chromium_sandbox=True, timeout=4000, args=[
            "--disable-background-networking", "--host-resolver-rules=MAP * ~NOTFOUND",
            "--disable-quic", "--proxy-server=http://127.0.0.1:0"])
        try:
            context = browser.new_context(offline=True, java_script_enabled=False, service_workers="block",
                accept_downloads=False, viewport={"width": _WIDTH, "height": _HEIGHT},
                device_scale_factor=2, reduced_motion="reduce")
            context.route("**/*", resources.route)
            tab = context.new_page()
            tab.set_default_timeout(5500)
            tab.goto(_PREFIX + "document")
            edges = _page_edges(*tab.evaluate(_LAYOUT))
            pages = len(edges) - 1
            if not 1 <= page <= pages:
                raise ValueError("Website page unavailable")
            start, end = edges[page-1:page+1]
            # Capture document coordinates without scrolling. Sticky headers
            # appear once, and cannot cover later lines or link targets.
            raw = tab.screenshot(type="png", full_page=True, timeout=3500,
                                 clip=dict(x=0, y=start, width=_WIDTH, height=end-start))
            boxes = tab.evaluate("""([start,end]) => {
                const out = [];
                for (const a of document.querySelectorAll('a[href],img[src]')) {
                    const url = a.href || a.currentSrc || a.src;
                    if (typeof url !== 'string' || url.length > 2048 ||
                        (a.tagName === 'IMG' && a.closest('a'))) continue;
                    const target = a.hash && document.getElementById(a.hash.slice(1));
                    for (const r of a.getClientRects()) {
                        if (r.bottom <= start || r.top >= end || r.right <= 0 || r.left >= innerWidth) continue;
                        if (!a.checkVisibility({opacityProperty:true,visibilityProperty:true})) continue;
                        out.push([url, r.x, r.y-start, r.width, r.height,
                            target ? target.getBoundingClientRect().top : null]);
                        if (out.length >= 64) return out;
                    }
                }
                return out;
            }""", [start,end])
        finally:
            browser.close()
    scale = min(1, _HEIGHT / (end-start))
    left = (_WIDTH - _WIDTH*scale) / 2
    pad = max(0, (_HEIGHT - (end-start)) // 2) if pages > 1 else 0
    links = []
    for url, x, y, w, h, top in boxes:
        x0, x1 = max(0, x), min(_WIDTH, x+w)
        y0, y1 = max(0, y), min(end-start, y+h)
        if x1-x0 < 2 or y1-y0 < 2:
            continue
        link = dict(x=(left+x0*scale)/_WIDTH, y=(pad+y0*scale)/_HEIGHT,
                    w=(x1-x0)*scale/_WIDTH, h=(y1-y0)*scale/_HEIGHT)
        if url.startswith(_PREFIX + "document#") and top is not None:
            link["page"] = max(1, min(pages, bisect_right(edges, round(top))))
        elif local and (name := _relative(url)) and name != "document" and name not in resources.embedded:
            link["path"] = os.path.join(resources.directory, name)
        else:
            continue
        links.append(link)
    # The Kindle resolves taps in order. Exact hits always win over the
    # extra finger room around short labels, even in a dense navigation bar.
    for link in links.copy():
        if link["h"] * _HEIGHT < 32:
            links.append(dict(link, x=link["x"]-8/_WIDTH, y=link["y"]-6/_HEIGHT,
                              w=link["w"]+16/_WIDTH, h=link["h"]+12/_HEIGHT))
    buf = io.BytesIO()
    with Image.open(io.BytesIO(raw)) as image:
        gray = image.convert("L")
        low, high = gray.getextrema()
        if low == high and pages == 1:
            raise ValueError("No visible page")
        canvas = Image.new("L", (2*_WIDTH, 2*_HEIGHT), 255)
        if scale < 1:
            gray = gray.resize((round(2*_WIDTH*scale), 2*_HEIGHT), Image.Resampling.LANCZOS)
        canvas.paste(gray, (round(left*2), pad*2))
        canvas.save(buf, "JPEG", quality=94)
    if buf.tell() > 2800000:
        raise ValueError("Image too large")
    return dict(kind="website", name=os.path.basename(path), page=page, pages=pages,
                image=base64.b64encode(buf.getvalue()).decode("ascii"), links=links)


def render_site(item, data, page, local=True):
    """Bound the whole browser lifetime, including startup and layout queries."""
    if not _SLOT.acquire(blocking=False):
        raise RuntimeError("Renderer busy")
    try:
        header = json.dumps([item.path, page, local]).encode() + b"\n"
        result = subprocess.run([sys.executable, os.path.abspath(__file__)],
            input=header + data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=9, check=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        return json.loads(result.stdout)
    finally:
        _SLOT.release()


if __name__ == "__main__":
    args = json.loads(sys.stdin.buffer.readline())
    print(json.dumps(_render(args[0], sys.stdin.buffer.read(), args[1], args[2])))
