# File previews on Kindle

Tap an underlined link in an assistant reply. Back closes the preview and keeps
the conversation page. A Markdown link can open another preview. The image
viewer uses KOReader's Close control, pinch zoom and pan. For multi-page PDFs,
tap the left or right third of the image to change pages.

Install `file_preview.py` and `website_preview.py` next to `companion.py`
and update the plugin together.
The Kindle uses the existing KOReader LuaSocket, RenderImage and ImageViewer.
Text needs only the Python standard library. The companion uses Pillow for
PNG, JPEG/JFIF, GIF, WebP, BMP, TIFF, ICO and AVIF (when available in Pillow).
PyMuPDF renders SVG and PDF. Camera rotation is applied before display. These optional packages
run on the host. Install with python -m pip install Pillow PyMuPDF if needed.
Images use a static grayscale JPEG rendition. GIF and WebP show the first frame.
PDF links, forms and scripts are inactive. SVG references and scripts are rejected.

## HTML

**Website** is the default for HTML links. The computer that owns the thread
renders an offline, static copy in sandboxed Chromium. To enable this view,
run these commands on that computer using the companion's Python environment.

    python -m pip install Pillow playwright
    python -m playwright install chromium

The Kindle needs no additional software. Tap Next or Prev, or swipe the page.
Website measures the page before splitting it. It prefers breaks between
sections, lines and figures. Short sections can have extra white space and
tall figures may shrink slightly. Sticky headers appear once. Zoom opens the
native image viewer. Close it to return to the same page. Tap a local link to open
a nested preview or an in-page link to jump to the target page. Back returns
to the previous preview or reply. Switching modes starts at the first page.

Each page uses a fresh browser context with networking, page JavaScript,
service workers and form submissions disabled. The companion intercepts
requests in memory without starting a file server. It allows relative CSS,
WOFF/WOFF2 fonts and supported raster images under the HTML file's directory.
PyMuPDF can also render local SVG images without external references.
The renderer also supports embedded base64 PNG, JPEG, GIF and WebP images.
Attachment previews cannot load sibling files. Remote links, form controls,
interactive widgets and animations are inactive. Native HTML details expand
so their answers are readable. Numbered carousel slides that overlap at the
same center are spaced around the active slide. Other script-dependent
layouts may overlap or omit content. Blocked images show available alt text.

Rendering is limited to one page request at a time, nine seconds per request,
100 pages, 96 asset requests, 16 MiB of local assets and 36 megapixels of images
in total. It sends one grayscale 1200 by 1440 image at a time. If Chromium is
unavailable, busy, times out or returns a blank single page, the first page
falls back to Reader. A failed page turn keeps the current page visible.

**Reader** uses KOReader's built-in ScrollHtmlWidget and MuPDF with fixed styles for
headings, lists, tables, quotations and code. Previous and Next turn pages.
The companion rebuilds the markup from allowed elements, discards source CSS,
scripts and forms, and replaces relative file references with numbered links.
Nothing loads automatically. Tap a local link or an image label to open it
under the same file access rules. Remote links are inactive. Pages that depend
on JavaScript and have no static content show an explanation. If the widget
is unavailable, the preview falls back to text. Reader omits embedded data
URLs and hidden or aria-hidden elements. In-page anchors display as text.

## Other formats and limits

Markdown images also open by tapping their labels.
Source and structured text use paged monospace text.
SVG comments and internal #id paint references render; scripts, event
handlers and external references are rejected.
Text accepts UTF-8 and UTF-16 with a byte order mark. Mermaid files show
source. Unknown extensions and unrecognized binary files are unsupported.

### Optional host formats

Install only the packages needed in the Python environment running the companion.
Restart the companion after installing them. No extra Kindle packages are required.

| Files | Preview | Python package |
| --- | --- | --- |
| HEIC, HEIF | First photo, including local HTML gallery images | pillow-heif |
| DOCX, PPTX, XLSX, ODT, ODS, ODP | Paragraphs, slide text or cell values | defusedxml |
| EPUB | Chapter text in archive order | defusedxml |
| ZIP, JAR, TAR, TGZ, GZ | Member names and sizes or expanded size | Standard library |
| SQLite, SQLite3, DB | Schema object names from an in-memory copy | Python with SQLite deserialize support |
| IPYNB | Cell source without outputs | Standard library |
| MP3, WAV, OGG, OGA, FLAC, AAC, M4A, Opus, AIFF, WEBA | Duration and stream details when mutagen supports the container | mutagen |
| MP4, MOV, M4V, MKV, WebM, AVI, OGV | First video frame | av and Pillow |
| TTF, OTF, WOFF, WOFF2 | Alphabet and numeral sample if FreeType supports the font | Pillow |

Document previews omit original layout, embedded images, macros and active content.
Spreadsheet formulas are never evaluated. Archives stay in memory and are never
unpacked to disk. Only the first frame is shown for videos and animated images.
Audio and video playback, encrypted documents, DjVu, RTF and disk images are
unsupported. Containers without mutagen metadata show an unavailable message.
The sample photograph in fixtures/astronaut.png is NASA's public
domain [portrait of Eileen Collins](https://flic.kr/p/r9qvLn) via scikit-image.

The plugin sends the thread ID and path to /api/file on the same machine with
the existing bearer header, proxy rules and response cap. Relative links use
the thread worktree or project root. Extra trusted roots can be configured with
T3_PROJECT_ROOTS using the host path separator. A project whose root is the
user's home directory is refused. Only add directories intended for sharing.
Attachment filenames must be mentioned in the thread or listed as message
attachments. Links drop #fragment anchors to open the file itself; duplicate
basenames in replies and Markdown previews get a parent-folder suffix like T3.
Paths are canonicalized and traversal is rejected. Downloads stay in memory. Input limits
are 8 MiB for documents and text, 12 MiB and 13 megapixels for raster images,
300,000 characters for text, and 2.8 MB per rendered JPEG. HTML accepts up to
2 MiB of source. Reader accepts up to 300,000 characters of sanitized markup.

## Device verification

Use a thread with a real Markdown link to fixtures/sample.md in this checkout.
For a thread outside the checkout, allow only the fixtures directory for the test.
With the Kindle awake and connected, run the following from the repository.

    py -3 tests/device_driver.py --developer-build --ip DEVICE_IP --thread-id THREAD_ID --capture-links shot-reply.png

This deploys a temporary copy of the local plugin with an opening action, restarts
KOReader and checks that the thread is frontmost with painted link coordinates.
It prints tap centers and installs the local release plugin on disk afterward.
The driver defaults to ~/.ssh/id_kindle_pw5 or T3_KINDLE_SSH_KEY. Keep captures
private and crop conversation identifiers before sharing.
