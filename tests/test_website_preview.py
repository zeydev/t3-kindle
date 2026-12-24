"""Offline website renderer tests. The integration tests require Chromium."""
import base64
import io
from pathlib import Path
from unittest.mock import patch

import pytest

from file_preview import FileAccessError, preview
from website_preview import Resources, _PREFIX


def request(root, page=1, view="website"):
    return preview({"path": ["index.html"], "page": [str(page)], "view": [view]}, [str(root)], None)


def test_asset_policy_and_limits(tmp_path):
    (tmp_path / "site.css").write_text("p {color:black}")
    (tmp_path / "token.txt").write_text("private")
    r = Resources(str(tmp_path / "index.html"), b"", True)
    assert r.asset(_PREFIX + "site.css", "stylesheet")[0] == "text/css"
    for url in ["https://example.invalid/file.css", "file:///site.css", _PREFIX + "token.txt",
                _PREFIX + "%2e%2e/site.css", _PREFIX + "%2fsite.css", _PREFIX + "C:/site.css",
                _PREFIX + "%5c%5cserver/site.css", _PREFIX + "%252e%252e/site.css"]:
        with pytest.raises(ValueError):
            r.asset(url, "stylesheet")
    with pytest.raises(ValueError):
        r.asset(_PREFIX + "site.css", "script")
    r.remaining = 0
    with pytest.raises(ValueError):
        r.asset(_PREFIX + "site.css", "stylesheet")
    r.local = False
    r.remaining = 1024
    with pytest.raises(ValueError):
        r.asset(_PREFIX + "site.css", "stylesheet")


def test_reader_and_failure_are_safe(tmp_path):
    (tmp_path / "index.html").write_text("<h1>Good</h1><script>bad()</script>")
    with patch("website_preview.render_site", side_effect=RuntimeError) as render:
        assert request(tmp_path, view="reader")["html"] == "<h1>Good</h1>"
        render.assert_not_called()
        result = request(tmp_path)
        assert result["fallback"] and result["html"] == "<h1>Good</h1>"
        with pytest.raises(FileAccessError, match="Website page unavailable"):
            request(tmp_path, 2)


def test_attachments_cannot_load_siblings(tmp_path):
    (tmp_path / "index.html").write_text("<p>Example</p>")
    with patch("website_preview.render_site") as render:
        preview({"path":["index.html"],"view":["website"]}, [str(tmp_path)], None,
                attachments=str(tmp_path))
        assert render.call_args.args[-1] is False


def test_offline_chromium_render_and_navigation(tmp_path):
    pytest.importorskip("playwright.sync_api")
    from PIL import Image
    Image.new("RGB", (40, 40), "black").save(tmp_path / "icon.png")
    (tmp_path / "main.css").write_text("body{margin:0} #box{height:900px;background:#888}")
    (tmp_path / "index.html").write_text("""
        <!doctype html><link rel="stylesheet" href="main.css">
        <img src="icon.png"><a href="menu.html">Menu</a>
        <a href="#end">End</a><a href="https://example.invalid">Web</a>
        <img src="https://example.invalid/remote.png">
        <script>document.body.innerHTML = 'Script ran'</script>
        <div id="box"></div><div id="end">Last line</div>""")
    first = request(tmp_path)
    assert first["kind"] == "website" and first["pages"] == 2
    assert {Path(link["path"]).name for link in first["links"] if "path" in link} == {"menu.html", "icon.png"}
    assert any(link.get("page") == 2 for link in first["links"])
    image = Image.open(io.BytesIO(base64.b64decode(first["image"])))
    assert image.size == (1200, 1440) and image.mode == "L"
    # Shorter page slices are vertically centered. Verify the actual tap
    # coordinates are over the local image after applying the margins.
    icon = next(link for link in first["links"] if link.get("path", "").endswith("icon.png"))
    center = (round((icon["x"]+icon["w"]/2)*1200), round((icon["y"]+icon["h"]/2)*1440))
    assert image.getpixel(center) < 5
    assert 130 < image.getpixel((80, 500)) < 145
    second = request(tmp_path, 2)
    assert second["page"] == 2 and second["image"] != first["image"]
    (tmp_path / "index.html").write_text("<style>body{display:none}</style><p>Reader</p>")
    assert request(tmp_path)["fallback"]


@pytest.mark.parametrize("source", ["", '<source srcset="https://example.invalid/remote.png">'])
def test_offline_picture_retries_local_original(tmp_path, source):
    pytest.importorskip("playwright.sync_api")
    from PIL import Image
    Image.new("RGB", (80, 80), "black").save(tmp_path / "original.png")
    (tmp_path / "index.html").write_text(
        f'<picture>{source}<img src="original.png" srcset="missing.png 1x" alt="Missing"></picture>'
    )
    result = request(tmp_path)
    assert result["kind"] == "website"
    link, = result["links"]
    assert Path(link["path"]).name == "original.png"
    image = Image.open(io.BytesIO(base64.b64decode(result["image"])))
    x = round((link["x"] + link["w"] / 2) * image.width)
    y = round((link["y"] + link["h"] / 2) * image.height)
    assert image.getpixel((x, y)) < 5


def test_breaks_preserve_figures_and_sections():
    from website_preview import _page_edges
    # A hero, tall phone mockup, FAQ and footer should each stay intact.
    ranges = [(30, 420, 4), (449, 1201, 12), (1227, 1850, 4), (1850, 2300, 4)]
    edges = _page_edges(2300, ranges)
    assert edges[0] == 0 and edges[-1] == 2300
    assert not any(a < edge < b for edge in edges for a, b, _ in ranges)
    with pytest.raises(ValueError):
        _page_edges(90000, [])


def test_website_svg_is_rasterized_and_external_references_rejected(tmp_path):
    pytest.importorskip("pymupdf")
    r = Resources(str(tmp_path / "index.html"), b"", True)
    svg = tmp_path / "logo.svg"
    svg.write_text('<svg xmlns="http://www.w3.org/2000/svg" width="70" height="40">'
                   '<circle cx="20" cy="20" r="10"/></svg>')
    mime, data = r.asset(_PREFIX + "logo.svg", "image")
    assert mime == "image/png" and data.startswith(b"\x89PNG")
    svg.write_text('<svg><image href="https://example.invalid/bad.png"/></svg>')
    with pytest.raises(FileAccessError):
        r.asset(_PREFIX + "logo.svg", "image")


def test_static_carousel_details_and_later_page_link(tmp_path):
    pytest.importorskip("playwright.sync_api")
    from PIL import Image
    (tmp_path / "index.html").write_text("""
        <!DOCTYPE html><style>
        body {margin:0}
        section {height:650px}
        .slide {position:absolute;top:0;left:220px;width:160px;height:100px;background:black}
        </style><section>
        <div class="slide" data-slot="0"></div>
        <div class="slide" data-slot="1" style="background:white"></div>
        <a href="#faq">Questions</a></section>
        <section id="faq"><details><summary>Question</summary>
        <a href="more.html">Read answer</a></details></section>""")
    first = request(tmp_path)
    assert first["pages"] == 2 and first["links"][0]["page"] == 2
    image = Image.open(io.BytesIO(base64.b64decode(first["image"])))
    assert image.getpixel((600, 150)) < 10
    second = request(tmp_path, 2)
    target = second["links"][0]
    assert Path(target["path"]).name == "more.html"
    assert 0 < target["y"] < 0.25
    assert second["links"][-1]["w"] > target["w"]


def test_embedded_only_html(tmp_path):
    pytest.importorskip("playwright.sync_api")
    from PIL import Image
    buf = io.BytesIO()
    Image.new("RGB", (40, 40), "black").save(buf, "PNG")
    encoded = base64.b64encode(buf.getvalue()).decode()
    (tmp_path / "index.html").write_text(f'<img loading="lazy" src="data:image/png;base64,{encoded}">')
    result = request(tmp_path)
    assert result["kind"] == "website" and result["links"] == []
    image = Image.open(io.BytesIO(base64.b64decode(result["image"])))
    assert image.getpixel((35, 35)) < 10


def test_scaled_phone_mockup_fits_its_screen(tmp_path):
    pytest.importorskip("playwright.sync_api")
    from PIL import Image
    (tmp_path / "index.html").write_text("""
        <!doctype html><style>
        body {margin:0}
        [role=img] {position:relative;overflow:hidden;width:180px;height:360px}
        .screen {position:absolute;width:200px;height:400px;transform:scale(.98);
                 transform-origin:top left;background:#ddd}
        .dock {position:absolute;bottom:10px;left:10px;right:10px;height:20px;background:black}
        </style><div role="img"><div class="screen"><div class="dock"></div></div></div>""")
    result = request(tmp_path)
    image = Image.open(io.BytesIO(base64.b64decode(result["image"])))
    # The dock should sit fully inside the frame with space below it.
    assert image.getpixel((180, 680)) < 10
    assert image.getpixel((180, 710)) > 200
    assert image.getpixel((350, 680)) > 200
