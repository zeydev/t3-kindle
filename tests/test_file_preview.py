import os
import pytest
from file_preview import classify_file, resolve_preview_file, FileAccessError

def test_classifies_all_preview_families():
    expected = {"md":"markdown", "py":"code", "json":"json", "yaml":"yaml",
                "toml":"toml", "csv":"csv", "xml":"xml", "html":"html",
                "css":"code", "svg":"svg", "png":"image", "jpeg":"image",
                "gif":"image", "webp":"image", "pdf":"document", "bin":"unsupported",
                "aac":"audio", "oga":"audio", "weba":"audio",
                "avi":"video", "ogv":"video", "webm":"video"}
    for ext, kind in expected.items():
        assert classify_file("x." + ext)[0] == kind

def test_resolver_blocks_traversal_and_symlink_escape(tmp_path):
    root = tmp_path / "project"; root.mkdir()
    outside = tmp_path / "outside.txt"; outside.write_text("secret")
    with pytest.raises(FileAccessError): resolve_preview_file(str(root / ".." / "outside.txt"), [str(root)])
    link = root / "link.txt"
    try: link.symlink_to(outside)
    except (OSError, NotImplementedError):
        if os.name != "nt":
            raise
        # Unprivileged Windows users can create directory junctions.
        import subprocess
        folder = tmp_path / "outside"
        folder.mkdir()
        outside.rename(folder / "outside.txt")
        junction = root / "junction"
        subprocess.run(["powershell", "-NoProfile", "-Command",
                        "New-Item -ItemType Junction -Path $env:TEST_LINK -Target $env:TEST_TARGET"],
                       env=dict(os.environ, TEST_LINK=str(junction), TEST_TARGET=str(folder)), check=True)
        link = junction / "outside.txt"
        assert link.is_file()
    with pytest.raises(FileAccessError): resolve_preview_file(str(link), [str(root)])

def test_resolver_bounds_size_and_reports_missing(tmp_path):
    root = tmp_path / "p"; root.mkdir()
    big = root / "big.txt"; big.write_bytes(b"x" * 20)
    with pytest.raises(FileAccessError, match="too large"): resolve_preview_file(str(big), [str(root)], max_bytes=10)
    with pytest.raises(FileAccessError, match="missing"): resolve_preview_file(str(root / "no.txt"), [str(root)])

def test_duplicate_names_are_independent(tmp_path):
    a = tmp_path / "a"; b = tmp_path / "b"; a.mkdir(); b.mkdir()
    (a / "same.md").write_text("a"); (b / "same.md").write_text("b")
    assert resolve_preview_file(str(a / "same.md"), [str(a)]).path != resolve_preview_file(str(b / "same.md"), [str(b)]).path

def test_real_reply_pipeline():
    from companion import _summarize_item
    item = _summarize_item("assistant_message", "completed", {
        "text": ("See [first](a/same.md), [second](b/same.md), "
                 "[dup.md](a/dup.md), [dup.md](b/dup.md), "
                 "[**Bold**](c.md#part), [<b>Tag</b>](d.md), "
                 "[photo](photo%20one.png), [web](https://example.invalid) "
                 "and `[code](fake.md)`.")
    })
    assert [link["path"] for link in item["links"]] == [
        "a/same.md", "b/same.md", "a/dup.md", "b/dup.md",
        "c.md", "d.md", "photo one.png"]
    assert [link["label"] for link in item["links"]] == [
        "first", "second", "dup.md · a", "dup.md · b",
        "Bold", "Tag", "photo"]
    assert "\ue1007\ue101" in item["text"] and "\ue1008\ue101" not in item["text"]


def test_literal_percent_and_file_uri_paths(tmp_path):
    from file_preview import preview
    (tmp_path / "report%20final.txt").write_text("literal", encoding="utf-8")
    result = preview({"path": ["report%20final.txt"]}, [str(tmp_path)], None)
    assert result["text"] == "literal"
    (tmp_path / "my file.txt").write_text("spaced", encoding="utf-8")
    uri = (tmp_path / "my file.txt").as_uri()
    assert preview({"path": [uri]}, [str(tmp_path)], None)["text"] == "spaced"
    (tmp_path / "anchor.md").write_text("# Heading", encoding="utf-8")
    from companion import _strip_markdown
    links = []
    _strip_markdown("[Guide](anchor.md#heading)", links=links)
    assert links == [{"label": "Guide", "path": "anchor.md"}]


def test_svg_comments_and_internal_references_render(tmp_path):
    from file_preview import preview, validate_svg
    pytest.importorskip("pymupdf")
    svg = tmp_path / "art.svg"
    svg.write_text(
        '<svg xmlns="http://www.w3.org/2000/svg" width="60" height="40">'
        '<!-- comment --><defs><linearGradient id="g">'
        '<stop offset="0" stop-color="#000"/><stop offset="1" stop-color="#fff"/>'
        '</linearGradient></defs><rect id="r" width="60" height="40" fill="url(#g)"/>'
        '<use href="#r"/></svg>', encoding="utf-8")
    validate_svg(svg.read_bytes())
    assert preview({"path": ["art.svg"]}, [str(tmp_path)], None)["image"]


@pytest.mark.parametrize("svg", [
    "<!DOCTYPE svg [<!ENTITY x 'y'>]><svg/>",
    '<svg><script>alert(1)</script></svg>',
    '<svg><image href="https://example.invalid/a.png"/></svg>',
    '<svg><rect fill="url(https://example.invalid/g)"/></svg>',
    '<svg onload="alert(1)"/><svg/>',
    '<svg><?xml-stylesheet href="https://example.invalid/x.css"?></svg>',
    '<svg><a href="data:image/svg+xml;base64,AA=="><rect/></a></svg>',
    '<svg><svg:script>alert(1)</svg:script></svg>',
    '<svg><use xlink:href="https://example.invalid/s.svg#x"/></svg>',
])
def test_svg_blocks_active_and_external_content(svg):
    from file_preview import validate_svg
    with pytest.raises(FileAccessError):
        validate_svg(svg.encode())


def test_svg_allows_encoded_internal_refs():
    from file_preview import validate_svg
    validate_svg(b'<svg><rect id="r" fill="url(&#35;g)"/><use href="&#x23;r"/></svg>')


def _api_file_fixture(tmp_path, monkeypatch):
    import json
    import sqlite3
    import companion
    db = tmp_path / "state.db"
    con = sqlite3.connect(db)
    con.executescript("""
        CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, workspace_root TEXT, deleted_at TEXT);
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, payload_json TEXT, deleted_at TEXT);
        CREATE TABLE orchestration_v2_projection_turn_items (thread_id TEXT, type TEXT, payload_json TEXT);
    """)
    project = tmp_path / "project"
    project.mkdir()
    (project / "notes.txt").write_text("Project notes", encoding="utf-8")
    (project / "my file.txt").write_text("Spaced", encoding="utf-8")
    (project / "links.md").write_text(
        "[dup.md](a/dup.md) [dup.md](b/dup.md)", encoding="utf-8")
    home = tmp_path / "home"
    attachments = home / "userdata" / "attachments"
    attachments.mkdir(parents=True)
    (home / "secret.txt").write_text("Secret", encoding="utf-8")
    (attachments / "a.txt").write_text("A", encoding="utf-8")
    (attachments / "data.txt").write_text("Data", encoding="utf-8")
    (attachments / "id123.txt").write_text("Attachment", encoding="utf-8")
    con.execute("INSERT INTO projection_projects VALUES (?,?,NULL)", ("p1", str(project)))
    con.execute("INSERT INTO projection_projects VALUES (?,?,NULL)", ("p2", str(home)))
    con.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,NULL)",
                ("t1", "p1", "{}"))
    con.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,NULL)",
                ("t2", "p2", "{}"))
    con.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?)", (
        "t1", "user_message",
        json.dumps({"text": "see data.txt", "attachments": [
            {"id": "id123", "name": "report.txt"}]})))
    con.commit()
    con.close()
    monkeypatch.setattr(companion, "_ro", lambda timeout=3: sqlite3.connect(db))
    monkeypatch.setattr(companion, "T3_HOME", str(home))
    monkeypatch.delenv("T3_PROJECT_ROOTS", raising=False)
    return project, home, attachments


def _call_api_file(companion, q):
    class FakeHandler:
        def send_json(self, payload, status=200):
            self.payload, self.status = payload, status
    fake = FakeHandler()
    companion.H.api_file(fake, q)
    return fake.status, fake.payload


def test_api_file_keeps_website_anchor_links(tmp_path, monkeypatch):
    import companion
    import file_preview
    _api_file_fixture(tmp_path, monkeypatch)
    monkeypatch.setattr(file_preview, "preview", lambda *args, **kwargs: {
        "kind": "website", "name": "site.html", "page": 1, "pages": 2, "image": "AA==",
        "links": [{"x": 0, "y": 0, "w": 0.5, "h": 0.5, "page": 2}],
    })
    status, payload = _call_api_file(companion, {
        "thread": ["t1"], "path": ["site.html"], "view": ["website"]})
    assert status == 200 and payload["links"][0]["page"] == 2
    assert "label" not in payload["links"][0]


def test_api_file_scopes_roots_and_attachments(tmp_path, monkeypatch):
    from unittest.mock import patch
    import companion
    project, home, attachments = _api_file_fixture(tmp_path, monkeypatch)
    assert _call_api_file(companion, {"thread": ["t1"], "path": ["notes.txt"]}) == (
        200, {"name": "notes.txt", "kind": "text", "page": 1, "text": "Project notes"})
    uri = (project / "my file.txt").as_uri()
    assert _call_api_file(companion, {"thread": ["t1"], "path": [uri]})[0] == 200
    assert _call_api_file(companion, {
        "thread": ["t1"], "path": [uri.replace("file:", "FILE:")]})[0] == 200
    status, payload = _call_api_file(companion, {
        "thread": ["t1"], "path": ["links.md"]})
    assert status == 200
    labels = [link["label"] for link in payload["links"]]
    assert len(labels) == 2 and labels[0].endswith("/a") and labels[1].endswith("/b")
    assert all(label.startswith("dup.md · ") for label in labels)
    cases = [
        ({"thread": ["t1"], "path": ["../secret.txt"]}, 422),
        ({"thread": ["t1"], "path": ["notes.txt"], "page": ["nope"]}, 422),
        ({"thread": ["missing"], "path": ["notes.txt"]}, 404),
        ({"thread": ["bad/id"], "path": ["notes.txt"]}, 400),
        ({"thread": ["t1"], "path": ["attachment://a.txt"]}, 422),
        ({"thread": ["t1"], "path": ["attachment://../data.txt"]}, 422),
    ]
    for q, expected in cases:
        status, payload = _call_api_file(companion, q)
        assert status == expected, (q, status, payload)
    status, payload = _call_api_file(companion, {
        "thread": ["t1"], "path": ["attachment://data.txt"]})
    assert status == 200 and payload["text"] == "Data"
    status, payload = _call_api_file(companion, {
        "thread": ["t1"], "path": ["attachment://id123.txt"]})
    assert status == 200 and payload["text"] == "Attachment"
    with patch.object(companion.os.path, "expanduser", lambda value: str(home)):
        status, payload = _call_api_file(companion, {"thread": ["t2"], "path": ["secret.txt"]})
        assert status == 422
        monkeypatch.setenv("T3_PROJECT_ROOTS", str(project))
        status, payload = _call_api_file(companion, {"thread": ["t2"], "path": ["notes.txt"]})
        assert status == 200 and payload["text"] == "Project notes"


def test_photo_titles_and_empty_alt_text():
    from companion import _strip_markdown
    links = []
    _strip_markdown(r'''![](<photos\my cat.heic> "Portrait") ![Web](https://example.invalid/pic.png)''',
                    links=links)
    assert links == [{"label": "my cat.heic", "path": r"photos\my cat.heic"}]


def test_preview_fixtures():
    import base64
    from pathlib import Path
    from file_preview import preview
    from companion import _strip_markdown
    root = Path(__file__).resolve().parents[1] / "fixtures"
    for file in root.glob("sample.*"):
        if file.suffix == ".bin":
            with pytest.raises(FileAccessError, match="Unsupported"):
                preview({"path":[file.name]}, [str(root)], _strip_markdown)
            continue
        result = preview({"path":[file.as_uri()]}, [str(root)], _strip_markdown)
        if file.suffix in (".png", ".jpeg", ".webp", ".gif", ".svg", ".pdf"):
            assert base64.b64decode(result["image"]).startswith(b"\xff\xd8")
        else:
            assert result["text"]
        if file.suffix == ".html":
            assert "Visible static text" in result["text"]
            assert "hidden" not in result["text"] and "https" not in result["text"]
        if file.suffix == ".md":
            assert result["links"][0]["path"] == str(root / "sample.json")


def test_link_policy(tmp_path):
    from file_preview import preview
    from companion import _strip_markdown
    for path in ("../secret", "%2e%2e/secret", "//server/file", "https://example.invalid"):
        with pytest.raises(FileAccessError):
            resolve_preview_file(path, [str(tmp_path)])
    (tmp_path / "bad.svg").write_text('<svg><image href="https://example.invalid"/></svg>')
    with pytest.raises(FileAccessError):
        preview({"path":["bad.svg"]}, [str(tmp_path)], _strip_markdown)


def test_static_html_only_emits_safe_markup_and_numbered_local_links(tmp_path):
    from file_preview import preview
    page = tmp_path / "page.html"
    page.write_text("""
        <style>@import 'https://example.invalid'</style>
        <script>secret()</script><iframe src="file:///secret">secret</iframe>
        <h1 onclick="secret()">Field &amp; stream</h1>
        <table style="background:url(secret)"><tr><td>Safe</td></tr></table>
        <a href="javascript:secret()">inactive</a>
        <img src="//example.invalid/a"><img src="%2e%2e/private">
        <a href="notes.json">Data</a>
        <img src="photo.jpg" alt="&lt;img&gt;" onerror="secret()">
    """, encoding="utf-8")
    result = preview({"path": [page.name]}, [str(tmp_path)], None)
    html = result["html"]
    assert "<h1>Field &amp; stream</h1>" in html
    assert "<table><tr><td>Safe</td></tr></table>" in html
    assert '<a href="kindlefile:1">Data</a>' in html
    assert '<a href="kindlefile:2">&lt;img&gt;</a>' in html
    assert [link["path"] for link in result["links"]] == [
        str(tmp_path / "notes.json"), str(tmp_path / "photo.jpg")]
    for unsafe in ("secret", "script", "style", "onclick", "iframe", "example.invalid", "<img"):
        assert unsafe not in html


def test_html_app_shell_and_image_only_page(tmp_path):
    from file_preview import preview
    page = tmp_path / "app.html"
    page.write_text('<div id="app"></div><script>render()</script>')
    with pytest.raises(FileAccessError, match="JavaScript is disabled"):
        preview({"path": [page.name]}, [str(tmp_path)], None)
    page.write_text('<img src="photo.jpg">')
    result = preview({"path": [page.name]}, [str(tmp_path)], None)
    assert result["text"] == "View image"
    assert result["links"] == [{"path": str(tmp_path / "photo.jpg")}]


def test_standalone_site_strips_embedded_assets_before_layout_limit(tmp_path):
    from file_preview import preview
    page = tmp_path / "site.html"
    page.write_text(
        '<div aria-hidden="true"><div>decorative</div>mockup</div>'
        '<img hidden src="private.png"><img src="data:image/png;base64,'
        + "A" * 400000 + '"><h1>Welcome</h1>'
        '<nav><a href="#intro">Intro</a><a href="#faq">FAQ</a></nav>')
    result = preview({"path": [page.name]}, [str(tmp_path)], None)
    assert result["html"].strip() == "<h1>Welcome</h1> Intro FAQ"
    assert not result["links"]


@pytest.mark.parametrize("content", ["<div>" * 65, "<br>" * 15001, "x" * 300001,
                                     "<style>" + " " * (2 * 1024 * 1024) + "</style>"])
def test_html_layout_limits(tmp_path, content):
    from file_preview import preview
    (tmp_path / "page.htm").write_text(content)
    with pytest.raises(FileAccessError, match="HTML"):
        preview({"path": ["page.htm"]}, [str(tmp_path)], None)

def _open_preview(path):
    from companion import _strip_markdown
    from file_preview import preview
    return preview({"path": [path.name]}, [str(path.parent)], _strip_markdown)


def test_all_desktop_text_extensions_and_utf16(tmp_path):
    from file_preview import TEXT_EXTENSIONS
    for name in ["Dockerfile", "Makefile", "go.mod", "LICENSE", ".gitignore"] + [
            "example" + ext for ext, kind in TEXT_EXTENSIONS.items() if kind not in ("svg", "html")]:
        path = tmp_path / name
        path.write_text("Example", encoding="utf-16")
        assert _open_preview(path)["text"] == "Example", name
    path.write_bytes(b"fake\0binary")
    with pytest.raises(FileAccessError, match="binary"):
        _open_preview(path)


@pytest.mark.parametrize("ext", "jpeg jpg jfif webp png bmp gif tif tiff ico avif heic heif".split())
def test_real_photo_decoders(tmp_path, ext):
    import base64
    import io
    from PIL import Image
    if ext in ("heic", "heif"):
        pytest.importorskip("pillow_heif").register_heif_opener()
    if ext == "avif" and ".avif" not in Image.registered_extensions():
        pytest.skip("No AVIF codec")
    path = tmp_path / ("photo." + ext)
    image = Image.new("RGB", (128, 128), "white")
    image.paste("black", (0, 0, 64, 128))
    image.save(path)
    result = _open_preview(path)
    actual = Image.open(io.BytesIO(base64.b64decode(result["image"])))
    assert actual.mode == "L"
    assert actual.getpixel((12, 32)) < 15 and actual.getpixel((100, 32)) > 240


def test_phone_rotation_and_size_limits(tmp_path):
    import io
    import base64
    from PIL import Image
    from website_preview import Resources, _PREFIX
    path = tmp_path / "phone.jpg"
    exif = Image.Exif()
    exif[274] = 6
    Image.new("RGB", (4032, 3024), "black").save(path, exif=exif)
    result = _open_preview(path)
    photo = Image.open(io.BytesIO(base64.b64decode(result["image"])))
    assert photo.size == (1500, 2000)
    assert photo.getpixel((1490, 1990)) < 10
    resources = Resources(str(tmp_path / "index.html"), b"", True)
    _, png = resources.asset(_PREFIX + path.name, "image")
    assert Image.open(io.BytesIO(png)).size == (3024, 4032)
    Image.new("L", (5000, 3000)).save(path)
    with pytest.raises(FileAccessError, match="dimensions"):
        _open_preview(path)


@pytest.mark.parametrize("ext,member,content", [
    ("docx", "word/document.xml", "<p><r><t>Example</t></r></p>"),
    ("xlsx", "xl/worksheets/sheet1.xml", "<row><c><is><t>Example</t></is></c></row>"),
    ("pptx", "ppt/slides/slide1.xml", "<p>Example</p>"),
    ("odt", "content.xml", "<p>Example</p>"),
    ("ods", "content.xml", "<p>Example</p>"),
    ("odp", "content.xml", "<p>Example</p>"),
    ("epub", "book/page.xhtml", "<p>Example</p><script>hidden</script>"),
])
def test_offline_document_extractors(tmp_path, ext, member, content):
    import zipfile
    pytest.importorskip("defusedxml")
    path = tmp_path / ("report." + ext)
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr(member, "<root>" + content + "</root>")
        archive.writestr("word/vbaProject.bin", "hidden")
    text = _open_preview(path)["text"]
    assert "Example" in text and "hidden" not in text


def test_archive_safety_and_document_bounds(tmp_path):
    import zipfile
    import gzip
    from file_preview import MAX_BYTES
    path = tmp_path / "list.zip"
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("../outside.txt", "hidden")
    text = _open_preview(path)["text"]
    assert "outside.txt" in text and "hidden" not in text
    assert not (tmp_path.parent / "outside.txt").exists()
    path = tmp_path / "huge.gz"
    path.write_bytes(gzip.compress(b"x" * (MAX_BYTES + 1)))
    with pytest.raises(FileAccessError, match="too large"):
        _open_preview(path)
    pytest.importorskip("defusedxml")
    path = tmp_path / "bad.docx"
    for content in [b'<!DOCTYPE p [<!ENTITY x "hidden">]><p>&x;</p>', b"x" * (MAX_BYTES + 1)]:
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("word/document.xml", content)
        with pytest.raises(FileAccessError):
            _open_preview(path)


def test_notebook_source_and_sqlite_schema_only(tmp_path):
    import sqlite3
    from contextlib import closing
    path = tmp_path / "data.sqlite"
    with closing(sqlite3.connect(path)) as db:
        db.execute("CREATE TABLE books (title TEXT)")
        db.execute("INSERT INTO books VALUES ('hidden')")
        db.commit()
    original = path.read_bytes()
    text = _open_preview(path)["text"]
    assert "books" in text and "hidden" not in text and path.read_bytes() == original
    path = tmp_path / "example.ipynb"
    path.write_text('{"cells":[{"cell_type":"code","source":["print(42)"],"outputs":["hidden"]}]}')
    text = _open_preview(path)["text"]
    assert "print(42)" in text and "hidden" not in text


def test_audio_summary(tmp_path):
    import wave
    pytest.importorskip("mutagen")
    path = tmp_path / "sound.wav"
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, 8000, 0, "NONE", "NONE"))
        wav.writeframes(bytes(16000))
    assert "1.0 seconds" in _open_preview(path)["text"]


def test_video_still(tmp_path):
    av = pytest.importorskip("av")
    from PIL import Image
    path = tmp_path / "clip.mp4"
    with av.open(str(path), mode="w") as video:
        stream = video.add_stream("mpeg4", rate=1)
        stream.width = stream.height = 64
        frame = av.VideoFrame.from_image(Image.new("RGB", (64, 64), "blue"))
        for packet in stream.encode(frame) + stream.encode():
            video.mux(packet)
    assert _open_preview(path)["image"]
