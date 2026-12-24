"""Secure file preview policy shared by the companion and tests.

The companion returns bytes only after authentication. Paths are resolved on
the owning machine and must remain below an explicitly configured root.
"""
from __future__ import annotations
import base64
import io
import json
import mimetypes
import os
import re
import subprocess
import zipfile
from html import escape, unescape
from html.parser import HTMLParser
from urllib.parse import unquote
from dataclasses import dataclass

MAX_BYTES = 8 * 1024 * 1024
IMAGE_MAX_BYTES = 12 * 1024 * 1024

TEXT_EXTENSIONS = {
    ".md":"markdown", ".markdown":"markdown", ".txt":"text", ".log":"text",
    ".py":"code", ".lua":"code", ".js":"code", ".ts":"code", ".tsx":"code",
    ".jsx":"code", ".java":"code", ".c":"code", ".h":"code", ".cpp":"code",
    ".rs":"code", ".go":"code", ".sh":"code", ".ps1":"code", ".css":"code",
    ".json":"json", ".yaml":"yaml", ".yml":"yaml", ".toml":"toml",
    ".csv":"csv", ".xml":"xml", ".html":"html", ".htm":"html", ".svg":"svg",
}
for ext in "mdown mkd mdx".split():
    TEXT_EXTENSIONS["." + ext] = "markdown"
for ext in ("jsonc json5 jsonl ndjson ini conf config tsv scss sass less mjs cjs mts cts "
            "pyi rb swift kt kts cc hpp cs php bash zsh fish sql graphql gql vue svelte r "
            "ex exs erl hs clj dart diff patch srt lock properties gradle bat cmd mmd mermaid").split():
    TEXT_EXTENSIONS["." + ext] = "code"
IMAGE_EXTENSIONS = {"." + ext: "image/" + fmt for fmt, exts in {
    "png": "png", "jpeg": "jpg jpeg jfif", "gif": "gif", "webp": "webp", "bmp": "bmp",
    "tiff": "tiff tif", "avif": "avif", "x-icon": "ico", "heic": "heic heif"
}.items() for ext in exts.split()}
DOCUMENT_EXTENSIONS = {".pdf":"application/pdf"}
EXTRA_FORMATS = { "." + ext: kind for kind, extensions in {
    "office": "docx xlsx pptx odt ods odp epub",
    "archive": "zip jar tar tgz gz",
    "notebook": "ipynb",
    "database": "db sqlite sqlite3",
    "font": "ttf otf woff woff2",
    "audio": "mp3 wav ogg oga flac aac m4a opus aiff weba",
    "video": "mp4 mov m4v mkv webm avi ogv",
}.items() for ext in extensions.split()}

@dataclass(frozen=True)
class PreviewFile:
    path: str
    name: str
    kind: str
    media_type: str
    size: int

class FileAccessError(ValueError):
    pass

def classify_file(path: str) -> tuple[str, str]:
    ext = os.path.splitext(path)[1].lower()
    if ext in TEXT_EXTENSIONS:
        return TEXT_EXTENSIONS[ext], "text/plain; charset=utf-8"
    if ext in IMAGE_EXTENSIONS:
        return "image", IMAGE_EXTENSIONS[ext]
    if ext in DOCUMENT_EXTENSIONS:
        return "document", DOCUMENT_EXTENSIONS[ext]
    if ext in EXTRA_FORMATS:
        return EXTRA_FORMATS[ext], "application/octet-stream"
    if re.fullmatch(r"dockerfile|containerfile|jenkinsfile|procfile|vagrantfile|brewfile|justfile|"
                    r"tiltfile|caddyfile|go\.(mod|sum|work)|(?:gnu)?makefile|gemfile|pipfile|"
                    r"podfile|rakefile|licen[cs]e|copying|readme|\.[a-z]*ignore|\.gitattributes|"
                    r"\.editorconfig", os.path.basename(path), re.I):
        return "text", "text/plain; charset=utf-8"
    return "unsupported", mimetypes.guess_type(path)[0] or "application/octet-stream"

def normalize_request_path(requested: str) -> str:
    """Decode a file:/// URI once; plain filesystem paths stay literal."""
    path = requested
    if path[:8].lower() == "file:///":
        path = unquote(path[7:])
    if os.name == "nt" and re.match(r"^/[a-zA-Z]:/", path):
        path = path[1:]
    return path


def resolve_preview_file(requested: str, allowed_roots, *, max_bytes=MAX_BYTES) -> PreviewFile:
    if not isinstance(requested, str) or not requested.strip():
        raise FileAccessError("missing file path")
    path = normalize_request_path(requested)
    path = re.sub(r"(?:#L?[0-9]+(?:-L?[0-9]+)?|:[0-9]+(?::[0-9]+)?)$", "", path)
    if (path.startswith(("//", "\\\\")) or "\x00" in path or
            ".." in re.split(r"[/\\]", path) or ":" in os.path.splitdrive(path)[1]):
        raise FileAccessError("Access denied.")
    roots = [os.path.realpath(r) for r in allowed_roots if r and os.path.isabs(r)]
    if not roots:
        raise FileAccessError("Access denied.")
    candidate = os.path.abspath(os.path.join(roots[0], path))
    target = os.path.realpath(candidate)
    for root in roots:
        try:
            if (os.path.dirname(root) != root and os.path.commonpath((root, candidate)) == root
                    and os.path.commonpath((root, target)) == root):
                break
        except ValueError:
            continue
    else:
        raise FileAccessError("Access denied.")
    if os.path.basename(target).lower() in {"token.txt", "t3_bearer.txt", "config.lua", ".env"}:
        raise FileAccessError("Access denied.")
    if not os.path.isfile(target):
        raise FileAccessError("File is missing.")
    size = os.path.getsize(target)
    kind, media = classify_file(target)
    if size > (IMAGE_MAX_BYTES if kind == "image" else max_bytes):
        raise FileAccessError("File is too large.")
    return PreviewFile(target, os.path.basename(target), kind, media, size)


class StaticHTML(HTMLParser):
    """Rebuild a limited document. Never pass source attributes or CSS to MuPDF."""
    allowed = set("p div h1 h2 h3 h4 h5 h6 br hr b strong i em u s small sub sup "
                  "blockquote pre code ul ol li dl dt dd table thead tbody tfoot tr td th "
                  "caption span".split())
    hidden_tags = set("head script style iframe object template svg math noscript form".split())
    void_tags = set("area base br col embed hr img input link meta param source track wbr".split())

    def __init__(self, directory):
        super().__init__()
        self.directory = directory
        self.parts = []
        self.plain = []
        self.links = []
        self.hidden = None
        self.hidden_depth = 0
        self.stack = []

    def local_link(self, value):
        target = (value or "").strip().split("#", 1)[0]
        decoded = unquote(target)
        if (not target or len(target) > 2048 or decoded.startswith(("#", "/", "\\"))
                or ":" in decoded or "\x00" in decoded or ".." in re.split(r"[/\\]", decoded)):
            return None
        self.links.append({"path": os.path.join(self.directory, decoded)})
        return '<a href="kindlefile:%d">' % len(self.links)

    def handle_starttag(self, tag, attrs):
        if self.hidden:
            if tag == self.hidden:
                self.hidden_depth += 1
            return
        attrs = dict(attrs)
        if (tag in self.hidden_tags or "hidden" in attrs
                or (attrs.get("aria-hidden") or "").lower() == "true"):
            if tag not in self.void_tags:
                self.hidden = tag
                self.hidden_depth = 1
            return
        if len(self.stack) >= 64 or len(self.parts) >= 15000:
            raise FileAccessError("HTML layout is too complex.")
        if tag == "img":
            link = self.local_link(attrs.get("src"))
            if link:
                label = attrs.get("alt") or "View image"
                self.parts.append(link + escape(label) + "</a>")
                self.plain.append(label)
            return
        if tag == "a":
            link = self.local_link(attrs.get("href"))
            if not link:
                if "pre" not in self.stack:
                    self.parts.append(" ")
                    self.plain.append(" ")
                return
            self.parts.append(link)
        elif tag in self.allowed:
            self.parts.append("<" + tag + ">")
        else:
            return
        if tag in ("p", "br", "div", "tr", "li", "h1", "h2", "h3"):
            self.plain.append("\n")
        if tag not in ("br", "hr"):
            self.stack.append(tag)

    def handle_endtag(self, tag):
        if self.hidden:
            if tag == self.hidden:
                self.hidden_depth -= 1
                if not self.hidden_depth:
                    self.hidden = None
            return
        if tag in self.stack:
            while self.stack:
                closed = self.stack.pop()
                self.parts.append("</" + closed + ">")
                if closed == tag:
                    break

    def handle_data(self, data):
        if not self.hidden:
            self.parts.append(escape(data))
            self.plain.append(data)

    def close(self):
        super().close()
        self.parts.extend("</" + tag + ">" for tag in reversed(self.stack))


def _svg_internal_ref(value):
    if isinstance(value, bytes):
        value = value.decode("utf-8", "ignore")
    return unescape(value).strip().startswith("#")


def validate_svg(data):
    if b"\x00" in data:
        raise FileAccessError("Embedded or external SVG resources are disabled.")
    markup = re.sub(rb"(?s)<!--.*?-->", b"", data)
    if (re.search(rb"(?i)<!", markup)
            or re.search(rb"(?i)<\?xml-stylesheet", markup)
            or re.search(rb"(?i)<\s*(?:[\w.-]+:)?(?:script|image|foreignObject|iframe|object|embed|audio|video|link)\b", markup)
            or re.search(rb"(?i)<[^>]+\son[a-z]+\s*=", markup)
            or re.search(rb"(?i)@import|javascript:|vbscript:", markup)):
        raise FileAccessError("Embedded or external SVG resources are disabled.")
    for match in re.finditer(rb"(?i)\b(?:[\w.-]+:)?href\s*=\s*(['\"])(.*?)\1", markup, re.S):
        if not _svg_internal_ref(match.group(2)):
            raise FileAccessError("Embedded or external SVG resources are disabled.")
    for match in re.finditer(rb"(?i)url\s*\(\s*(['\"]?)(.*?)\1\s*\)", markup, re.S):
        if not _svg_internal_ref(match.group(2)):
            raise FileAccessError("Embedded or external SVG resources are disabled.")


MAX_IMAGE_PIXELS = 13_000_000


def open_photo(data, media_type=None):
    from PIL import Image
    formats = ["PNG", "JPEG", "GIF", "WEBP", "TIFF", "BMP", "ICO"]
    if "AVIF" in Image.registered_extensions().values():
        formats.append("AVIF")
    if media_type == "image/heic":
        try:
            from pillow_heif import register_heif_opener
        except ImportError:
            raise FileAccessError("HEIC needs pillow-heif on this machine.")
        register_heif_opener()
        formats.append("HEIF")
    image = Image.open(io.BytesIO(data), formats=formats)
    if image.width * image.height > MAX_IMAGE_PIXELS:
        image.close()
        raise FileAccessError("Image dimensions are too large.")
    return image


def raster(data, item, page):
    try:
        if item.kind == "image":
            from PIL import Image, ImageOps
            with open_photo(data, item.media_type) as image:
                image.thumbnail((2000, 2500), Image.Resampling.LANCZOS)
                rgba = ImageOps.exif_transpose(image).convert("RGBA")
                canvas = Image.new("L", rgba.size, 255)
                canvas.paste(rgba.convert("L"), mask=rgba.getchannel("A"))
                buf = io.BytesIO()
                canvas.save(buf, "JPEG", quality=90)
                return buf.getvalue(), 1
        import pymupdf
        fmt = "svg" if item.kind == "svg" else "pdf"
        if fmt == "pdf" and not data.startswith(b"%PDF-"):
            raise FileAccessError("Unsupported document.")
        if fmt == "svg":
            validate_svg(data)
        with pymupdf.open(stream=data, filetype=fmt) as doc:
            pg = doc[page-1]
            scale = min(1800 / pg.rect.width, 2300 / pg.rect.height)
            pix = pg.get_pixmap(matrix=pymupdf.Matrix(scale, scale), colorspace=pymupdf.csGRAY, annots=False)
            return pix.tobytes("jpeg"), len(doc)
    except FileAccessError:
        raise
    except ImportError:
        raise FileAccessError("Image or document renderer unavailable on this machine.")
    except Exception:
        raise FileAccessError("Unsupported or damaged image or document.")


def preview(q, roots, strip, *, attachments=None):
    path = q["path"][0] if q.get("path") else ""
    page = max(1, int(q.get("page", ["1"])[0]))
    item = resolve_preview_file(path, roots)
    if item.kind == "unsupported":
        raise FileAccessError("Unsupported file type.")
    with open(item.path, "rb") as f:
        data = f.read(item.size)
    result = dict(name=item.name, kind=item.kind, page=page)
    if item.kind in EXTRA_FORMATS.values():
        try:
            body = extra_preview(item, data)
        except FileAccessError:
            raise
        except ImportError as exc:
            raise FileAccessError(f"Preview requires {exc.name} on this machine.")
        except Exception:
            raise FileAccessError("Unsupported or damaged " + item.kind + " file.")
        if isinstance(body, str):
            if len(body) > 300000:
                raise FileAccessError("Text is too large for Kindle preview.")
            result["text"] = body or "No readable content."
            return result
        image, result["pages"] = body, 1
    elif item.kind in ("image", "document", "svg"):
        image, result["pages"] = raster(data, item, page)
    else:
        image = None
    if image is not None:
        if len(image) > 2800000:
            raise FileAccessError("Rendered image is too large.")
        result["image"] = base64.b64encode(image).decode("ascii")
        return result
    try:
        encoding = "utf-16" if data.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig"
        text = data.decode(encoding).replace("\r\n", "\n").replace("\r", "\n")
    except UnicodeError:
        raise FileAccessError("Unsupported text encoding.")
    if re.search(r"[\x00-\x08\x0b\x0e-\x1f]", text):
        raise FileAccessError("Unsupported binary file.")
    if item.kind == "html":
        if len(data) > 2 * 1024 * 1024:
            raise FileAccessError("HTML is too large.")
        parser = StaticHTML(os.path.dirname(item.path))
        parser.feed(text)
        parser.close()
        text = "".join(parser.plain)
        if q.get("view") == ["website"]:
            try:
                from website_preview import render_site
                local = not attachments or not os.path.normcase(item.path).startswith(
                    os.path.normcase(os.path.realpath(attachments)) + os.sep)
                return render_site(item, data, page, local)
            except (ImportError, OSError, RuntimeError, ValueError, subprocess.SubprocessError):
                if page > 1:
                    raise FileAccessError("Website page unavailable. Try Reader.")
                result["fallback"] = True
        if not text.strip():
            raise FileAccessError("No static HTML content to preview. JavaScript is disabled.")
        result["html"] = "".join(parser.parts)
        if len(result["html"]) > 300000:
            raise FileAccessError("HTML is too large.")
        result["links"] = parser.links
    if item.kind == "markdown":
        links = []
        text = strip(text, links=links)
        for link in links:
            if not link["path"].startswith(("file:", "attachment:")):
                link["path"] = os.path.join(os.path.dirname(item.path), link["path"])
        result["links"] = links
    if len(text) > 300000:
        raise FileAccessError("Text is too large for Kindle preview.")
    result["text"] = text
    return result

def _office_text(archive, ext):
    """Read only document content. Never extract members or follow relationships."""
    from defusedxml.ElementTree import fromstring

    remaining = MAX_BYTES

    def xml(name):
        nonlocal remaining
        info = archive.getinfo(name)
        if info.file_size > remaining or info.compress_type not in (0, 8):
            raise FileAccessError("Document content is too large or unsupported.")
        remaining -= info.file_size
        return fromstring(archive.read(info), forbid_dtd=True)

    def tag(node):
        return node.tag.rsplit("}", 1)[-1]

    def content(node):
        return "".join(node.itertext()).strip()

    names = archive.namelist()
    if ext == ".xlsx":
        shared = []
        if "xl/sharedStrings.xml" in names:
            shared = [content(si) for si in xml("xl/sharedStrings.xml")]
        for name in sorted(names, key=lambda s: (len(s), s)):
            if not re.fullmatch(r"xl/worksheets/sheet\d+\.xml", name):
                continue
            yield name.split("/")[-1][:-4]
            for row in xml(name).iter():
                if tag(row) == "row":
                    cells = []
                    for cell in row:
                        value = next((content(v) for v in cell if tag(v) in ("v", "is")), "")
                        if cell.get("t") == "s" and value:
                            value = shared[int(value)]
                        cells.append(value)
                    yield " | ".join(cells)
        return
    if ext == ".docx":
        files = ["word/document.xml"]
    elif ext == ".pptx":
        files = sorted((n for n in names if re.fullmatch(r"ppt/slides/slide\d+\.xml", n)),
                       key=lambda s: (len(s), s))
    elif ext == ".epub":
        files = [n for n in names if n.lower().endswith((".xhtml", ".html", ".htm"))]
    else:
        files = ["content.xml"]
    for i, name in enumerate(files, 1):
        if ext == ".pptx":
            yield f"Slide {i}"
        if ext == ".epub":
            # Parse offline HTML as plain text. Ignore any links and media.
            info = archive.getinfo(name)
            if info.file_size > remaining or info.compress_type not in (0, 8):
                raise FileAccessError("Book content is too large or unsupported.")
            remaining -= info.file_size
            parser = StaticHTML("")
            parser.feed(archive.read(info).decode("utf-8-sig"))
            parser.close()
            yield "".join(parser.plain).strip()
        else:
            for node in xml(name).iter():
                if tag(node) in ("p", "h"):
                    yield content(node)


def _archive_lines(data, ext):
    if ext in (".zip", ".jar"):
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for info in archive.infolist():
                yield f"{info.filename}    {info.file_size:,} bytes"
        return
    import gzip
    import tarfile
    if ext in (".tgz", ".gz"):
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as source:
            data = source.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise FileAccessError("Expanded archive is too large.")
        if ext == ".gz" and data[257:262] != b"ustar":
            yield f"Gzip content    {len(data):,} bytes"
            return
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
        for info in archive:
            yield f"{info.name}    {info.size:,} bytes"


def _media_preview(data, ext, kind):
    if kind == "audio":
        import mutagen
        track = mutagen.File(io.BytesIO(data))
        if track is None or getattr(track, "info", None) is None:
            raise FileAccessError("Audio details unavailable for this format.")
        info = track.info
        return (f"{ext[1:].upper()} audio\n\nDuration    {info.length:.1f} seconds\n"
                f"Sample rate {getattr(info, 'sample_rate', '?')} Hz\n"
                f"Channels    {getattr(info, 'channels', '?')}\n"
                f"File size   {len(data):,} bytes\n\nPlayback is unavailable.")
    from PIL import Image, ImageDraw, ImageFont
    if kind == "font":
        image = Image.new("L", (1200, 900), 255)
        draw = ImageDraw.Draw(image)
        for i, line in enumerate(("Aa Bb Cc 123", "ABCDEFGHIJKLM", "NOPQRSTUVWXYZ",
                                  "abcdefghijklm", "nopqrstuvwxyz", "0123456789 !?&")):
            font = ImageFont.truetype(io.BytesIO(data), 90 if i else 125)
            draw.text((45, 30 + i * 140), line, font=font, fill=0)
    else:
        import av
        fmt = ("matroska" if ext in (".webm", ".mkv") else
               "avi" if ext == ".avi" else "ogg" if ext == ".ogv" else "mov")
        # Force a local container, disallow external streams and playlists.
        with av.open(io.BytesIO(data), format=fmt, options={"protocol_whitelist": "pipe"}) as movie:
            stream = movie.streams.video[0]
            if not 0 < stream.width * stream.height <= 12000000:
                raise FileAccessError("Video dimensions are too large.")
            stream.thread_count = 1
            frame = next(movie.decode(stream))
            if frame.width * frame.height > 12000000:
                raise FileAccessError("Video dimensions are too large.")
            image = frame.to_image().convert("L")
            image.thumbnail((1800, 2300))
    out = io.BytesIO()
    image.save(out, "JPEG", quality=90)
    return out.getvalue()


def extra_preview(item, data):
    ext = os.path.splitext(item.name)[1].lower()
    if item.kind in ("font", "video", "audio"):
        return _media_preview(data, ext, item.kind)
    if item.kind == "database":
        import sqlite3
        from contextlib import closing
        if not data.startswith(b"SQLite format 3\0"):
            raise FileAccessError("Unsupported database.")
        with closing(sqlite3.connect(":memory:")) as db:
            db.deserialize(data)
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("PRAGMA query_only=ON")
            rows = db.execute("SELECT type, name FROM sqlite_schema ORDER BY name LIMIT 501")
            return "SQLite schema\n\n" + "\n".join(f"{t}    {name}" for t, name in rows)
    if item.kind == "notebook":
        cells = json.loads(data)["cells"]
        lines = (f"[{cell['cell_type']}]\n{''.join(cell['source'])}\n" for cell in cells)
    elif item.kind == "archive":
        lines = _archive_lines(data, ext)
    else:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            return _bounded_lines(_office_text(archive, ext))
    return _bounded_lines(lines)


def _bounded_lines(lines):
    result = []
    size = 0
    for line in lines:
        size += len(line) + 1
        if size > 290000 or len(result) >= 5000:
            result.append("[Preview truncated]")
            break
        result.append(line)
    return "\n".join(result)
