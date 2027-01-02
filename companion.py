#!/usr/bin/env python3
"""Kindle Companion v0: text-only T3 thread list/show/send over LAN.

Stdlib only. Calls the desktop app's bundled t3 CLI directly
(same env t3.cmd sets), no shell involved.
"""
import ipaddress
import base64, hashlib, html, json, math, os, re, secrets, socket, sqlite3, struct, subprocess, sys, threading, time, uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, quote, unquote

BASE = os.path.dirname(os.path.abspath(__file__))
T3_HOME = os.path.abspath(os.path.expanduser(os.environ.get("T3CODE_HOME") or "~/.t3"))


def desktop_paths():
    if sys.platform == "darwin":
        return os.path.join(T3_HOME, "bin", "t3"), None
    # Read the path recorded by the official desktop launcher, never execute
    # shell text from it. Electron resolves bin.mjs inside the ASAR itself.
    candidates = []
    override = os.environ.get("T3CODE_DESKTOP_EXE")
    if override:
        candidates.append(override)
    else:
        try:
            with open(os.path.join(T3_HOME, "bin", "t3.cmd"), encoding="utf-8-sig") as launcher:
                for line in launcher:
                    match = re.match(r'^"([^"]+\.exe)"\s+"[^"]+server\.asar\\apps\\server\\dist\\bin\.mjs"', line, re.I)
                    if match and os.path.isabs(match[1]):
                        candidates.append(match[1])
        except (OSError, UnicodeError):
            pass
        for root in (os.path.join(os.environ.get("LOCALAPPDATA", os.path.expanduser(r"~\AppData\Local")), "Programs"),
                     os.environ.get("ProgramFiles")):
            if root:
                for name in ("T3 Code (Beta).exe", "T3 Code.exe"):
                    candidates.append(os.path.join(root, "t3code", name))
    exe = next((path for path in candidates if os.path.isfile(path) and
                os.path.isfile(os.path.join(os.path.dirname(path), "resources", "server.asar"))), candidates[0])
    return exe, os.path.join(os.path.dirname(exe), "resources", "server.asar", "apps", "server", "dist", "bin.mjs")


T3_EXE, T3_BIN = desktop_paths()
T3_DIR = os.path.dirname(T3_EXE)
PORT = int(os.environ.get("KINDLE_COMPANION_PORT", "8765"))
TOKEN_FILE = os.path.join(BASE, "token.txt")
T3_BEARER_FILE = os.path.join(BASE, "t3_bearer.txt")
SERVER_RUNTIME = os.path.join(T3_HOME, "userdata", "server-runtime.json")
USERDATA = os.path.join(T3_HOME, "userdata")
SETTINGS_JSON = os.path.join(USERDATA, "settings.json")
STATE_DB = os.path.join(USERDATA, "statev2.sqlite")

def load_token():
    if os.path.exists(TOKEN_FILE):
        return open(TOKEN_FILE).read().strip()
    tok = secrets.token_urlsafe(24)
    open(TOKEN_FILE, "w").write(tok)
    return tok

# Importing the companion for diagnostics must not provision credentials.
TOKEN = load_token() if __name__ == "__main__" or os.path.exists(TOKEN_FILE) else secrets.token_urlsafe(24)

_auth_failures = {}
_auth_lock = threading.Lock()

def _token_ok(seg):
    if not seg:
        return False
    try:
        # Bytes compare: compare_digest on str requires ASCII-only
        # input; a non-ASCII URL segment must not raise and drop the
        # handler.
        return secrets.compare_digest(str(seg).encode("utf-8", "replace"), TOKEN.encode("utf-8"))
    except Exception:
        return False

def _auth_failed(ip):
    # Cheap throttle: >10 failed token checks in a minute costs 2s.
    try:
        now = time.time()
        with _auth_lock:
            lst = [t for t in _auth_failures.get(ip, []) if now - t < 60]
            lst.append(now)
            _auth_failures[ip] = lst[-70:]
            while len(_auth_failures) > 512:
                _auth_failures.pop(next(iter(_auth_failures)))
        if len(lst) > 10:
            time.sleep(2)
    except Exception:
        pass

def _valid_tid(tid):
    # Thread IDs are argv/SQL values; keep them identifier-shaped so a
    # leading "-" can never be parsed as a CLI flag by the t3 CLI.
    return (isinstance(tid, str) and 0 < len(tid) <= 256
            and not tid.startswith("-")
            and re.fullmatch(r"[A-Za-z0-9:_.\-]+", tid) is not None)
cache = {}
_json_bytes_cache = {}  # id(obj) -> (obj, encoded bytes); see H.send_json
# RLock: cache_invalidate() is called from inside `with cache_lock` blocks.
cache_lock = threading.RLock()

_t3_sem = threading.BoundedSemaphore(2)

class _T3Busy(Exception):
    # The CLI spawn never started (both semaphore slots held for the
    # whole budget). Distinct from a subprocess timeout: NOTHING was
    # sent, so callers must not report "outcome unknown, may have
    # been delivered" for this case (R19 QA, DeepSeek sidebar 1).
    pass

def run_t3(args, timeout=60, *, stdin_text=None):
    env = dict(os.environ)
    command = [T3_EXE]
    if T3_BIN is not None:
        command.append(T3_BIN)
        env["ELECTRON_RUN_AS_NODE"] = "1"
        env["T3CODE_DESKTOP_CLI_LAUNCHER"] = "1"
        env["T3CODE_CLI_PATH"] = os.path.join(T3_HOME, "bin", "t3.cmd")
    env["T3CODE_HOME"] = T3_HOME
    # encoding must be explicit: under the scheduled task the locale is
    # cp1252, which crashes on UTF-8 CLI output (smart quotes, bullets).
    # Bounded concurrency: each spawn is an Electron process (100s MB);
    # uncapped parallel cold misses can OOM the companion silently.
    # The semaphore wait shares the caller's budget: work queued past
    # the plugin's timeout must never start (it would duplicate sends
    # and creates after the user was told they failed).
    _t0c = time.time()
    # One shared deadline (R19 QA B2): queue wait + run must fit the
    # caller's budget in total, or a "failed" send can still land late
    # and duplicate after the user was told it failed.
    _deadline = _t0c + timeout
    if not _t3_sem.acquire(timeout=max(0.1, _deadline - time.time())):
        raise _T3Busy("t3 busy: no spawn slot within budget")
    _tsem = time.time()
    try:
        popen_kw = {}
        if sys.platform.startswith("win"):
            popen_kw["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
        # Both thread start and send accept "-" for stdin. Binary mode avoids
        # Windows argv limits, option parsing and newline translation in prompts.
        if stdin_text is not None:
            popen_kw["stdin"] = subprocess.PIPE
        p = subprocess.Popen(command + args, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=env, **popen_kw)
        try:
            data = stdin_text.encode("utf-8") if stdin_text is not None else None
            out, err = p.communicate(input=data, timeout=max(0.5, _deadline - time.time()))
            out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            # Kill the whole tree: a grandchild holding the pipes would
            # otherwise wedge communicate() (and any cache lock) forever.
            try:
                if sys.platform.startswith("win"):
                    subprocess.run(["taskkill", "/PID", str(p.pid), "/T", "/F"],
                                   capture_output=True, timeout=10)
                else:
                    p.kill()
            except Exception:
                pass
            try:
                p.communicate(timeout=10)
            except Exception:
                # Kill-failure path: reap the direct child best-effort
                # before releasing the slot so we do not leak processes.
                try:
                    p.kill()
                except Exception:
                    pass
                try:
                    p.wait(timeout=5)
                except Exception:
                    pass
            raise subprocess.TimeoutExpired(args, timeout)
        _msc = (time.time() - _t0c) * 1000
        if _msc > 500:
            sys.stderr.write("[%s slow-cli] %s ms=%.0f (sem=%.0fms rc=%s)\n"
                             % (time.strftime("%H:%M:%S"), "command",
                                _msc, (_tsem - _t0c) * 1000, p.returncode))
        return subprocess.CompletedProcess(p.args, p.returncode, out, err)
    finally:
        _t3_sem.release()

def run_json(args, timeout=60):
    p = run_t3(args, timeout)
    out = (p.stdout or "").strip()
    if p.returncode != 0 and not out:
        raise RuntimeError(f"t3 failed ({p.returncode}): {(p.stderr or '')[:300]}")
    return json.loads(out)

_cache_key_locks = {}
_cache_key_refs = {}
_cache_gens = {}

def cache_invalidate(key):
    # Pop + generation bump: a computation already in flight for this
    # key must not store its (pre-mutation) result over the pop.
    with cache_lock:
        cache.pop(key, None)
        _cache_gens[key] = _cache_gens.get(key, 0) + 1

def cache_invalidate_thread(tid):
    # Every per-thread cache key that mutations can affect. R19 QA:
    # briefcounts/childcount/showhtml/search/models were never
    # invalidated, so a Kindle send could leave stale page counts,
    # child totals, the HTML fallback page, and search hits behind.
    cache_invalidate(f"show:{tid}")
    cache_invalidate(f"children:{tid}")
    cache_invalidate(f"briefcounts:{tid}")
    cache_invalidate(f"childcount:{tid}")
    cache_invalidate(f"showhtml:{tid}")

def cache_invalidate_sidebar():
    cache_invalidate("list")
    cache_invalidate("threads")
    cache_invalidate("archived")
    cache_invalidate("waiting")
    cache_invalidate("search-list")

def _invalidate_mutation(tid):
    # R20 cleanup: the per-thread + sidebar pair every mutation
    # endpoint repeats (11 sites). cache_invalidate already takes
    # cache_lock internally (RLock), so no outer lock is needed.
    # (The R20 regex sweep collapsed this body's own two calls into
    # a self-call — caught by the companion suite's mutation tests.)
    cache_invalidate_thread(tid)
    cache_invalidate_sidebar()
    with _search_lock:
        _search_bodies.pop(tid, None)

def _loads_dict(s):
    # R20 cleanup: the try/except json.loads-or-{} guard copied at
    # 10 sites. Non-dict top levels normalize to {} as before.
    try:
        v = json.loads(s or "{}")
    except Exception:
        return {}
    return v if isinstance(v, dict) else {}

def _ro(timeout=3):
    # R20 cleanup: one place for the read-only DB connect (22 sites).
    return sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=timeout)

def _settled_of(p):
    # R20 cleanup: settled derivation shared by list + detail paths
    # (was duplicated verbatim in both).
    return (p.get("settledOverride") == "settled"
            or (bool(p.get("settledAt")) and not p.get("unsettledAt")
                and p.get("settledOverride") != "unsettled"))

# R20 cleanup: one status vocabulary (was two near-identical maps).
_STATUS_MAP = {"completed": "completed", "failed": "failed", "error": "failed",
               "interrupted": "interrupted", "cancelled": "interrupted",
               "rolled_back": "interrupted", "queued": "queued",
               "running": "running", "preparing": "running",
               "starting": "running", "waiting": "running"}

def cached(key, ttl, fn):
    # Single-flight per key: concurrent sidebar/thread polls on a cache
    # miss share one computation instead of duplicating CLI spawns.
    # The wait is TIMED (10s): an unbounded acquire wedges every poller
    # behind one stuck computation; on timeout we serve the stale
    # value when one exists instead of failing the poll outright.
    # Entries are LRU-ordered (hits/stores move to the end), so FIFO
    # eviction drops the least-recently-used, not hot keys like "list".
    now = time.time()
    t_req = time.time()
    with cache_lock:
        gen0 = _cache_gens.get(key, 0)
        ent = cache.get(key)
        if ent and isinstance(ent[1], BaseException) and now - ent[0] < 10:
            raise ent[1]
        if ent and not isinstance(ent[1], BaseException) and now - ent[0] < ttl:
            cache[key] = cache.pop(key)
            return ent[1]
        klock = _cache_key_locks.get(key)
        if klock is None:
            klock = threading.Lock()
            _cache_key_locks[key] = klock
        _cache_key_refs[key] = _cache_key_refs.get(key, 0) + 1
        # Prune only locks nobody holds or waits on (refcount 0);
        # clearing the dict wholesale would break single-flight.
        if len(_cache_key_locks) > 2048:
            for _k in [k for k in _cache_key_locks if _cache_key_refs.get(k, 0) == 0]:
                _cache_key_locks.pop(_k, None)
                _cache_key_refs.pop(_k, None)
    t_waited = time.time()
    if not klock.acquire(timeout=25):
        with cache_lock:
            _cache_key_refs[key] = _cache_key_refs.get(key, 1) - 1
            if _cache_key_refs[key] <= 0:
                _cache_key_refs.pop(key, None)
            ent = cache.get(key)
        if ent and not isinstance(ent[1], BaseException):
            with cache_lock:
                if key in cache:
                    cache[key] = cache.pop(key)
            return ent[1]
        if ent and isinstance(ent[1], BaseException) and time.time() - ent[0] < 10:
            raise ent[1]
        raise TimeoutError(f"cache computation busy for {key}")
    t_locked = time.time()
    try:
        now = time.time()
        with cache_lock:
            ent = cache.get(key)
            if ent and isinstance(ent[1], BaseException) and now - ent[0] < 10:
                raise ent[1]
            if ent and not isinstance(ent[1], BaseException) and now - ent[0] < ttl:
                cache[key] = cache.pop(key)
                return ent[1]
            # Bound cache growth (per-thread show:/children: keys accumulate).
            while len(cache) > 256:
                cache.pop(next(iter(cache)))
        try:
            val = fn()
        except BaseException as e:
            # Share the failure briefly so queued waiters do not each
            # re-run the full (possibly long) computation serially —
            # but NEVER evict a last-good value to do it (R19 QA,
            # usage blocker): a failed background SWR rebuild used to
            # replace good windows with an exception entry, leaving
            # later opens stuck on the "updating" placeholder forever.
            # With a good (even stale) entry present we keep it; the
            # next caller sees age >= ttl and retries the computation.
            with cache_lock:
                if _cache_gens.get(key, 0) == gen0:
                    _cur = cache.get(key)
                    if not (_cur and not isinstance(_cur[1], BaseException)):
                        cache.pop(key, None)
                        cache[key] = (time.time(), e)
            raise
        with cache_lock:
            if _cache_gens.get(key, 0) == gen0:
                cache.pop(key, None)
                cache[key] = (time.time(), val)
        _done = time.time()
        if _done - t_req > 0.35:
            sys.stderr.write(
                "[%s slow-cache] key=%s total=%.0fms cache-lock=%.0fms flight-wait=%.0fms compute=%.0fms\n"
                % (time.strftime("%H:%M:%S"), str(key).partition(":")[0], (_done - t_req) * 1000,
                   (t_waited - t_req) * 1000, (t_locked - t_waited) * 1000,
                   (_done - t_locked) * 1000))
        return val
    finally:
        klock.release()
        with cache_lock:
            _cache_key_refs[key] = _cache_key_refs.get(key, 1) - 1
            if _cache_key_refs[key] <= 0:
                _cache_key_refs.pop(key, None)

_swr_inflight = set()

def _swr_spawn(key, ttl, fn):
    # One background refresh per key; concurrent callers all get the
    # stale value immediately instead of stacking on the lock.
    with cache_lock:
        if key in _swr_inflight:
            return
        _swr_inflight.add(key)
    def _run():
        try:
            cached(key, ttl, fn)
        except Exception as _swr_err:
            # R19 QA: log SWR failures; the stale value below stays
            # authoritative, but a permanently broken rebuild must be
            # visible in the server log instead of vanishing silently.
            sys.stderr.write("[%s swr-refresh-failed] key=%s %s\n"
                             % (time.strftime("%H:%M:%S"), str(key).partition(":")[0], type(_swr_err).__name__))
        finally:
            with cache_lock:
                _swr_inflight.discard(key)
    try:
        threading.Thread(target=_run, name="swr-" + key[:24], daemon=True).start()
    except Exception:
        with cache_lock:
            _swr_inflight.discard(key)

def cached_swr(key, ttl, fn, max_stale=300, block_cold=True):
    # Stale-while-revalidate. On a loaded PC a cold DB rebuild can take
    # seconds to tens of seconds (measured: list build 5-19s, usage
    # scan 18s, limits WS 1.5-2s); making a Kindle tap wait on that was
    # the lag. A fresh value returns as-is; an expired value younger
    # than ttl+max_stale returns IMMEDIATELY while one background
    # thread refreshes it. A miss or an invalidated key still computes
    # synchronously so user-action landings see post-mutation state
    # (block_cold=False instead raises TimeoutError and warms behind).
    now = time.time()
    stale_val = None
    with cache_lock:
        ent = cache.get(key)
        if ent and not isinstance(ent[1], BaseException):
            age = now - ent[0]
            if age < ttl:
                cache[key] = cache.pop(key)
                return ent[1]
            if age < ttl + max_stale:
                stale_val = ent[1]
    if stale_val is not None:
        _swr_spawn(key, ttl, fn)
        return stale_val
    if not block_cold:
        _swr_spawn(key, ttl, fn)
        raise TimeoutError(f"cache warming for {key}")
    return cached(key, ttl, fn)

# --- T3 WebSocket Effect RPC client (stdlib only, verified live) ---
# One connection per call: handshake with the scoped bearer, send one
# Request frame, read until the matching Exit (or stream predicate), close.
# Frame format: {"_tag":"Request","id":N,"tag":...,"payload":...,"headers":[]}
# The headers array is mandatory; missing/invalid headers kill the request.

def _ws_send_frame(sock, opcode, payload):
    mask = os.urandom(4)
    ln = len(payload)
    if ln < 126:
        hdr = bytes([0x80 | opcode, 0x80 | ln])
    elif ln < 65536:
        hdr = bytes([0x80 | opcode, 0x80 | 126]) + struct.pack(">H", ln)
    else:
        hdr = bytes([0x80 | opcode, 0x80 | 127]) + struct.pack(">Q", ln)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(hdr + mask + masked)

class _WSClient:
    def __init__(self, sock, initial=b""):
        self.sock = sock
        self.buf = initial or b""
        self.queue = []

    def _read_exact(self, n):
        while len(self.buf) < n:
            # One absolute deadline per message: each recv gets only the
            # remaining budget, so a trickling peer cannot extend it.
            remaining = getattr(self, "_deadline", None)
            if remaining is not None:
                left = remaining - time.time()
                if left <= 0:
                    raise socket.timeout("T3 WS message deadline")
                self.sock.settimeout(left)
            chunk = self.sock.recv(min(65536, max(4096, n - len(self.buf))))
            if not chunk:
                raise RuntimeError("T3 WS closed during read")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def recv_message(self, timeout):
        if self.queue:
            return self.queue.pop(0)
        self._deadline = time.time() + timeout
        self.sock.settimeout(timeout)
        payload = b""
        skipped = 0
        while True:
            hdr = self._read_exact(2)
            fin = hdr[0] >> 7
            op = hdr[0] & 0xF
            masked = hdr[1] >> 7
            ln = hdr[1] & 0x7F
            if ln == 126:
                ln = struct.unpack(">H", self._read_exact(2))[0]
            elif ln == 127:
                ln = struct.unpack(">Q", self._read_exact(8))[0]
            if ln > 16 * 1024 * 1024:
                raise RuntimeError("T3 WS frame too large")
            mask = self._read_exact(4) if masked else b""
            data = self._read_exact(ln) if ln else b""
            if masked:
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
            if op == 0x9:  # ping -> pong
                _ws_send_frame(self.sock, 0xA, data)
                skipped += 1
                if skipped > 200:
                    raise RuntimeError("T3 WS too many control frames")
                continue
            if op == 0x8:
                raise RuntimeError("T3 WS closed by server")
            if op in (0x1, 0x2):
                payload = data
            elif op == 0x0:
                payload += data
            else:
                skipped += 1
                if skipped > 200:
                    raise RuntimeError("T3 WS too many control frames")
                continue
            if fin:
                text = payload.decode("utf-8", "replace")
                # Server may pack several JSON values separated by \x1e.
                parts = [p for p in text.split("\x1e") if p.strip()]
                if len(parts) > 1:
                    self.queue.extend(parts[1:])
                    return parts[0]
                return text

    def send_text(self, text):
        _ws_send_frame(self.sock, 0x1, text.encode("utf-8"))

def _ws_connect(host, port, path, bearer):
    key = base64.b64encode(os.urandom(16)).decode()
    lines = [f"GET {path} HTTP/1.1", f"Host: {host}:{port}",
             "Upgrade: websocket", "Connection: Upgrade",
             f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13",
             f"Authorization: Bearer {bearer}"]
    sock = socket.create_connection((host, port), timeout=10)
    try:
        sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        buf = b""
        hs_start = time.time()
        while b"\r\n\r\n" not in buf:
            if time.time() - hs_start > 10 or len(buf) > 65536:
                raise RuntimeError("T3 WS handshake too slow/large")
            chunk = sock.recv(4096)
            if not chunk:
                raise RuntimeError("T3 WS closed during handshake")
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n")[0] + b" ":
            raise RuntimeError(f"T3 WS handshake failed: {head[:200]!r}")
        return sock, rest
    except Exception:
        try:
            sock.close()
        except Exception:
            pass
        raise

def _exit_error_message(ex):
    cause = ex.get("cause") if isinstance(ex, dict) else None
    items = cause if isinstance(cause, list) else [cause]
    for it in items:
        if not isinstance(it, dict):
            continue
        if it.get("_tag") == "Fail":
            err = it.get("error") or {}
            if isinstance(err, dict):
                return str(err.get("message") or err.get("detail") or err)[:400]
            return str(err)[:400]
        if it.get("_tag") == "Die":
            return str(it.get("defect") or "T3 dispatch defect")[:400]
    return json.dumps(ex, ensure_ascii=False)[:400]

_ws_pool_lock = threading.Lock()
_ws_rpc_lock = threading.Lock()  # serializes pooled send/recv (R19 QA B1)
_ws_pool = {}  # (port, bearer-hash) -> (sock, client, last_used)
_ws_creds = [None]  # [(mtimes, port, bearer, pool_key)] — swapped atomically
_ws_req_seq = [100]

def _t3_ws_rpc(tag, payload, timeout=25, stream=False, stream_until=None, max_frames=25, settle_seconds=0.0):
    # Persistent-connection fast path (speed pass 2026-12-17): a cold
    # handshake cost ~400ms on the loaded PC (first dispatch measured
    # 554ms, warm 26ms). Reuse one pooled socket per (port, bearer);
    # any failure drops the socket and falls back to a fresh connect.
    # Non-stream calls only: streams keep the isolated one-shot socket
    # so a pooled stream can never interleave frames.
    # Mtime-cached loader (hill-climb): port/bearer change only on a
    # T3 restart or token reissue, both of which rewrite these files;
    # two stats replace two reads + a JSON parse + a SHA per dispatch.
    _mt = (os.path.getmtime(SERVER_RUNTIME) if os.path.exists(SERVER_RUNTIME) else 0,
           os.path.getmtime(T3_BEARER_FILE) if os.path.exists(T3_BEARER_FILE) else 0)
    _cached_creds = _ws_creds[0]
    if _cached_creds is not None and _cached_creds[0] == _mt:
        port, bearer, pool_key = _cached_creds[1], _cached_creds[2], _cached_creds[3]
    else:
        try:
            with open(SERVER_RUNTIME, encoding="utf-8") as _f:
                runtime = json.loads(_f.read())
            port = int(runtime.get("port") or 3773)
        except Exception:
            port = 3773
        try:
            with open(T3_BEARER_FILE, encoding="utf-8") as _f:
                bearer = _f.read().strip()
        except Exception:
            bearer = ""
        pool_key = (port, hashlib.sha256(bearer.encode()).hexdigest()[:12])
        _ws_creds[0] = (_mt, port, bearer, pool_key)
    if len(bearer) < 20:
        raise RuntimeError("T3 bearer missing (t3_bearer.txt). Reissue the scoped session token.")
    path = "/ws?orchestrationProtocol=2&clientCapabilities=httpUsageLimitSources&connectionMethod=direct"
    pooled = not stream
    # Serialize pooled RPCs (R19 QA B1): one socket, one in-flight
    # request at a time — concurrent send/recv interleaved frames and
    # each caller discarded the other's response.
    if pooled:
        _ws_rpc_lock.acquire()
    sock = client = None
    if pooled:
        with _ws_pool_lock:
            ent = _ws_pool.get(pool_key)
            if ent and time.time() - ent[2] < 300:
                sock, client = ent[0], ent[1]
                _ws_req_seq[0] += 1
                req_id = _ws_req_seq[0]
            else:
                sock = client = None
                if ent:
                    _ws_pool.pop(pool_key, None)
                    try:
                        ent[0].close()
                    except Exception:
                        pass
    if sock is None:
        try:
            sock, initial = _ws_connect("127.0.0.1", port, path, bearer)
        except Exception:
            if pooled:
                _ws_rpc_lock.release()
            raise
        client = _WSClient(sock, initial)
        req_id = 1
        if pooled:
            with _ws_pool_lock:
                _ws_pool[pool_key] = (sock, client, time.time())
    try:
        client.send_text(json.dumps({"_tag": "Request", "id": req_id, "tag": tag,
                                     "payload": payload, "headers": []}))
        end = time.time() + timeout
        chunks = []
        settle_deadline = None
        while True:
            remaining = end - time.time()
            if remaining <= 0:
                if stream and chunks:
                    return chunks
                raise RuntimeError(f"T3 WS timed out waiting for {tag}")
            recv_timeout = remaining
            if settle_deadline is not None:
                left = settle_deadline - time.time()
                if left <= 0:
                    return chunks
                recv_timeout = left
            try:
                raw = client.recv_message(max(0.5, recv_timeout))
            except socket.timeout:
                if stream and chunks:
                    return chunks
                raise RuntimeError(f"T3 WS timed out waiting for {tag}")
            try:
                msg = json.loads(raw)
            except Exception:
                continue
            if not isinstance(msg, dict):
                continue
            if msg.get("_tag") == "Chunk" and msg.get("requestId") == req_id:
                vals = msg.get("values") or []
                chunks.append(vals)
                if stream:
                    if stream_until is not None and stream_until(vals):
                        if settle_seconds > 0 and settle_deadline is None:
                            settle_deadline = time.time() + settle_seconds
                        elif settle_deadline is None:
                            return chunks
                    if len(chunks) >= max_frames:
                        return chunks
                continue
            if msg.get("_tag") == "Exit" and msg.get("requestId") == req_id:
                ex = msg.get("exit") or {}
                if ex.get("_tag") == "Success":
                    if pooled:
                        with _ws_pool_lock:
                            ent2 = _ws_pool.get(pool_key)
                            if ent2 and ent2[0] is sock:
                                _ws_pool[pool_key] = (sock, client, time.time())
                    return ex.get("value")
                raise RuntimeError(_exit_error_message(ex))
    except Exception:
        # Pooled socket is unusable after an error/timeout: drop it so
        # the next call reconnects instead of reusing a desynced stream.
        if pooled:
            with _ws_pool_lock:
                ent3 = _ws_pool.get(pool_key)
                if ent3 and ent3[0] is sock:
                    _ws_pool.pop(pool_key, None)
        try:
            sock.close()
        except Exception:
            pass
        raise
    finally:
        if not pooled:
            try:
                sock.close()
            except Exception:
                pass
        else:
            _ws_rpc_lock.release()

def dispatch_command(command):
    # Returns (ok, note). Surfaces the server's own failure message verbatim.
    try:
        cmd = dict(command)
        cmd.setdefault("commandId", str(uuid.uuid4()))
        _t0d = time.time()
        try:
            value = _t3_ws_rpc("orchestration.dispatchCommand", cmd, timeout=30)
        finally:
            _msd = (time.time() - _t0d) * 1000
            if _msd > 300:
                sys.stderr.write("[%s slow-dispatch] type=%s ms=%.0f\n"
                                 % (time.strftime("%H:%M:%S"), command.get("type"), _msd))
        seq = value.get("sequence") if isinstance(value, dict) else None
        return True, (f"Done (seq {seq})." if seq is not None else "Done.")
    except Exception as e:
        return False, str(e)[:400]

def parse_iso(ts):
    if not ts:
        return None
    try:
        dt = datetime.fromisoformat(str(ts).replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except Exception:
        return None

def age_label(updated_at, now=None):
    dt = parse_iso(updated_at)
    if dt is None:
        return ""
    diff = int(((now or datetime.now(timezone.utc)) - dt).total_seconds())
    if diff < 60:
        return "now"
    if diff < 3600:
        return f"{diff // 60}m"
    if diff < 86400:
        return f"{diff // 3600}h"
    return f"{diff // 86400}d"

def _task_wait(con, tid, status, provider_id=None):
    """Return (blocked, since) without mistaking a user question for a task."""
    if status == "completed":
        rows = con.execute(
            "SELECT payload_json FROM orchestration_v2_projection_provider_threads "
            "WHERE thread_id=? AND provider_thread_id=?" if provider_id else
            "SELECT payload_json FROM orchestration_v2_projection_provider_threads WHERE thread_id=?",
            (tid, provider_id) if provider_id else (tid,))
        for raw, in rows:
            for task in _loads_dict(raw).get("pendingBackgroundTasks") or []:
                if isinstance(task, dict) and task.get("taskId") and (
                        task.get("awaited") is True or task.get("kind") in ("subagent", "background_task")):
                    return True, ""
        return False, ""
    if status != "running":
        return False, ""
    # Match desktop's blockedOnThreadWait. Include pending in the SQL
    # predicate so SQLite can use the partial active-items index.
    blocked, since = False, ""
    for kind, state, raw in con.execute(
            "SELECT type,status,payload_json FROM orchestration_v2_projection_turn_items "
            "WHERE thread_id=? AND status IN ('pending','running','waiting') AND run_id=("
            "SELECT run_id FROM orchestration_v2_projection_runs WHERE thread_id=? "
            "AND status='running' ORDER BY ordinal DESC LIMIT 1)", (tid, tid)):
        if state == "pending" or kind not in ("command_execution", "dynamic_tool", "subagent",
                "file_change", "file_search", "web_search", "compaction"):
            continue
        item = _loads_dict(raw)
        if kind == "subagent" and item.get("origin") == "app_owned":
            continue
        tool = "_" + str(item.get("toolName") or "")
        args = item.get("input")
        if kind != "dynamic_tool" or not (tool.endswith("_t3_thread_wait") or (
                tool.endswith("_delegate_task") and isinstance(args, dict) and args.get("mode") == "wait")):
            return False, ""
        blocked = True
        started = item.get("startedAt")
        if started and (not since or started < since):
            since = started
    return blocked, since


def _sidebar_state(con, tid, thread, status):
    """Extra T3 sidebar labels. Keep the lifecycle status for actions and polling."""
    share = thread.get("guestShare") or {}
    if any(m.get("status") == "pending" for m in share.get("messages") or []):
        return "request"
    if status == "preparing":
        return "preparing"
    if status == "running" and thread.get("activeProviderThreadId"):
        row = con.execute(
            "SELECT json_extract(payload_json,'$.goal.status') "
            "FROM orchestration_v2_projection_provider_threads WHERE provider_thread_id=?",
            (thread["activeProviderThreadId"],)).fetchone()
        if row and row[0] == "active":
            return "goal"
    if status == "failed":
        # A failed tool inside a successful run is not a provider failure.
        row = con.execute(
            "SELECT json_extract(i.payload_json,'$.failure.class') "
            "FROM orchestration_v2_projection_turn_items i "
            "JOIN orchestration_v2_projection_runs r ON r.run_id=i.run_id "
            "WHERE i.thread_id=? AND i.type='error' AND i.status='failed' "
            "AND i.node_id=json_extract(r.payload_json,'$.rootNodeId') "
            "AND r.run_id=(SELECT run_id FROM orchestration_v2_projection_runs "
            "WHERE thread_id=? ORDER BY ordinal DESC LIMIT 1) "
            "ORDER BY i.updated_at DESC,i.ordinal DESC,i.turn_item_id DESC LIMIT 1",
            (tid, tid)).fetchone()
        if row and row[0] == "usage_limit":
            return "limited"
    return ""


def _sidebar_outcome(thread):
    """Only a finished run newer than the last visit can need attention."""
    status = thread.get("status")
    if thread.get("waitingForInput") or thread.get("waitingOnTask") or status not in ("completed", "failed", "error", "interrupted"):
        return ""
    completed = parse_iso(thread.get("completedAt"))
    visited = parse_iso(thread.get("lastVisitedAt"))
    if not completed or (visited and visited >= completed):
        return ""
    return "failed" if status == "error" else status


def _thread_group(value):
    if not isinstance(value, dict):
        return None
    gid, name = value.get("id"), value.get("name")
    if not isinstance(gid, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", gid):
        return None
    if not isinstance(name, str) or not name.strip() or len(name) > 80 or re.search(r"[\x00-\x1f\x7f-\x9f]", name):
        return None
    group = {"id": gid, "name": name.strip()}
    if isinstance(value.get("icon"), dict):
        group["icon"] = value["icon"]
    return group


def derive_section(t, now=None):
    # Kindle keeps background waits alongside ongoing runs.
    # snoozed > settled > pinned > working > active, with T3's
    # exceptions: a snoozed thread that is waiting on the user or
    # failed surfaces instead of staying snoozed, queued threads are
    # never settled, and approval-blocked threads leave Working.
    now = now or datetime.now(timezone.utc)
    until = parse_iso(t.get("snoozedUntil"))
    attention = bool(t.get("waitingForInput")) or (t.get("status") or "") in ("failed", "error")
    if t.get("snoozed") and (until is None or until > now) and not attention:
        return "snoozed"
    queued = (t.get("status") or "") == "queued" or _as_int(t.get("queuedCount")) > 0
    if t.get("settled") and not queued:
        return "settled"
    if t.get("pinned"):
        return "pinned"
    if t.get("group"):
        return "active"
    # A provider can finish its own run while an awaited task is still active.
    if not t.get("waitingForInput") and (t.get("waitingOnTask") or t.get("status") == "running"):
        return "working"
    return "active"

def _initials(name):
    words = re.findall(r"[A-Za-z0-9]+", name or "")
    if not words:
        return ""
    if len(words) == 1:
        return words[0][:2].upper()
    return (words[0][0] + words[1][0]).upper()

def _visible_thread_rows(con):
    return con.execute(
        "SELECT thread_id, project_id, title, provider_instance_id, updated_at, "
        "payload_json FROM orchestration_v2_projection_threads "
        "WHERE deleted_at IS NULL AND archived_at IS NULL "
        "AND json_extract(payload_json,'$.lineage.parentThreadId') IS NULL "
        "ORDER BY updated_at DESC LIMIT 3000").fetchall()


def _db_thread_records():
    # Sidebar thread list from the projection DB. The CLI `thread list`
    # only returns the "No project" MCP-launched subset, while desktop T3
    # shows threads across every project. Returns CLI-shaped dicts.
    out = []
    try:
        con = _ro(3)
        try:
            active = {}
            active_states = {}
            for tid_a, req_at, phase in con.execute(
                    "SELECT thread_id, COALESCE(json_extract(payload_json, '$.startedAt'), requested_at), status "
                    "FROM orchestration_v2_projection_runs "
                    "WHERE status IN ('running','preparing','starting','waiting') "
                    "ORDER BY ordinal ASC"):
                active_states[tid_a] = phase
                _dt = parse_iso(req_at)
                active[tid_a] = (_dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                                 if _dt else (req_at or ""))
            latest_status = {}
            completed_at = {}
            for tid_r, st, finished in con.execute(
                    "SELECT r.thread_id, r.status, r.completed_at FROM orchestration_v2_projection_runs r "
                    "WHERE r.ordinal = (SELECT MAX(r2.ordinal) FROM "
                    "orchestration_v2_projection_runs r2 WHERE r2.thread_id = r.thread_id)"):
                latest_status[tid_r] = st
                completed_at[tid_r] = finished
            waiting_kinds = {}
            for _wtid, _wkind in con.execute(
                    "SELECT thread_id, kind FROM orchestration_v2_projection_runtime_requests "
                    "WHERE status='pending' ORDER BY created_at"):
                if _wtid not in waiting_kinds or waiting_kinds[_wtid] == "user_input":
                    waiting_kinds[_wtid] = _wkind or ""
            # Top-level threads only (subagents nest under their parent);
            # without this filter the recency window is mostly subagents.
            # R20 cleanup: only RUNNING children are counted — the
            # childCount total was built per row and read nowhere.
            running_child_counts = {}
            for parent_id, child_tid in con.execute(
                    "SELECT json_extract(payload_json,'$.lineage.parentThreadId'), thread_id "
                    "FROM orchestration_v2_projection_threads "
                    "WHERE deleted_at IS NULL AND archived_at IS NULL "
                    "AND json_extract(payload_json,'$.lineage.parentThreadId') IS NOT NULL"):
                if parent_id and child_tid in active:
                    running_child_counts[parent_id] = running_child_counts.get(parent_id, 0) + 1
            rows = _visible_thread_rows(con)
            for thread_id, project_id, title, inst_id, updated_at, payload_json in rows:
                p = _loads_dict(payload_json)
                lineage = p.get("lineage") if isinstance(p.get("lineage"), dict) else {}
                ms = p.get("modelSelection") if isinstance(p.get("modelSelection"), dict) else {}
                settled = _settled_of(p)
                snoozed_until = p.get("snoozedUntil") or ""
                if thread_id in active:
                    status = "running"
                elif latest_status.get(thread_id) in ("running", "preparing", "starting", "waiting"):
                    status = "running"
                else:
                    status = _STATUS_MAP.get(latest_status.get(thread_id) or "", "completed")
                blocked, since = (False, "") if thread_id in waiting_kinds else _task_wait(
                    con, thread_id, "running" if thread_id in active else latest_status.get(thread_id),
                    p.get("activeProviderThreadId"))
                # R20 cleanup: childCount/runtimeMode/interactionMode/
                # pendingBackgroundTasks dropped — built per row on
                # every list scan and read nowhere on this path (the
                # detail path keeps its own copies in _db_thread_header).
                out.append({
                    "threadId": thread_id,
                    "title": title or p.get("title") or "",
                    "projectId": project_id or p.get("projectId") or "",
                    "providerInstanceId": inst_id or p.get("providerInstanceId") or "",
                    "model": ms.get("model") or "",
                    "status": status,
                    "group": _thread_group(p.get("group")),
                    "workingSince": active.get(thread_id, ""),
                    "sidebarState": _sidebar_state(con, thread_id, p, active_states.get(thread_id, status)),
                    "parentThreadId": lineage.get("parentThreadId") or "",
                    "runningChildCount": running_child_counts.get(thread_id, 0),
                    "pinned": bool(p.get("pinnedAt")),
                    "settled": settled,
                    "snoozed": bool(snoozed_until),
                    "snoozedUntil": snoozed_until,
                    "waitingForInput": thread_id in waiting_kinds,
                    "waitingOnTask": blocked,
                    "waitingSince": (since or completed_at.get(thread_id) or "") if blocked else "",
                    "waitingKind": waiting_kinds.get(thread_id, ""),
                    "completedAt": completed_at.get(thread_id),
                    "lastVisitedAt": p.get("lastVisitedAt") or "",
                    "autoSettle": p.get("autoSettleDisabledAt") is None,
                    "updatedAt": updated_at or p.get("updatedAt") or "",
                })
        finally:
            con.close()
    except Exception:
        # None = DB error (vs [] = genuinely empty). Callers must not
        # treat a transient hiccup as "no threads" and fall back to a
        # multi-second CLI spawn while holding cache locks.
        return None
    return out

def _thread_list_source():
    rows = _db_thread_records()
    if rows:
        return rows
    if rows is None:
        # R19 QA: a DB error (None) is NOT an empty thread list.
        # Raising makes cached() store a short-lived exception entry
        # instead of a fake-empty list valid for the full TTL, while
        # SWR surfaces keep serving their last-good payload.
        raise RuntimeError("thread list DB unavailable")
    return run_json(["thread", "list", "--json"], timeout=10)

def _load_projects():
    projects = {}
    try:
        con = _ro(2)
        try:
            cur = con.execute(
                "SELECT project_id, title, project_icon_json FROM projection_projects "
                "WHERE deleted_at IS NULL")
            for pid, title, icon_json in cur.fetchall():
                icon_kind, icon_name, mono = "", "", ""
                try:
                    icon = json.loads(icon_json) if icon_json else {}
                except Exception:
                    icon = {}
                if isinstance(icon, dict):
                    icon_kind = icon.get("kind") or ""
                    icon_name = icon.get("name") or ""
                    mono = icon.get("text") or ""
                name = title or ""
                projects[pid] = {"projectId": pid, "name": name,
                                 "initials": mono or _initials(name),
                                 "iconKind": icon_kind, "iconName": icon_name}
        finally:
            con.close()
    except Exception as _proj_err:
        # R19 QA: an empty dict here is indistinguishable from "no
        # projects" and poisons cache for the full TTL. Raise so
        # cached_swr keeps serving the previous good value.
        raise RuntimeError(f"projects unavailable: {str(_proj_err)[:160]}") from _proj_err
    return projects

def _load_settings_bits():
    # Whitelisted fields only: settings.json also holds provider env/secrets.
    bits = {"favorites": [], "providerInstances": {}, "preferences": {}, "priceOverrides": {}}
    try:
        s = json.loads(open(SETTINGS_JSON, encoding="utf-8").read())
    except Exception as _set_err:
        # Same poison-cache rule as projects: missing settings must
        # degrade to the previous good bits, not empty everything.
        raise RuntimeError(f"settings unavailable: {str(_set_err)[:160]}") from _set_err
    if not isinstance(s, dict):
        return bits
    for f in (s.get("favorites") or []):
        if isinstance(f, dict) and f.get("model"):
            bits["favorites"].append({"provider": f.get("provider") or "", "model": f.get("model") or ""})
    insts = s.get("providerInstances") or {}
    if isinstance(insts, dict):
        for iid, inst in insts.items():
            if isinstance(inst, dict):
                bits["providerInstances"][iid] = {
                    "id": iid,
                    "icon": provider_icon(iid, inst),
                    "driver": inst.get("driver") or iid,
                    "displayName": inst.get("displayName") or iid,
                    "enabled": bool(inst.get("enabled", True)),
                }
    upo = s.get("usagePriceOverrides") or {}
    if isinstance(upo, dict):
        for mk, mv in upo.items():
            if isinstance(mv, dict) and mv.get("inputCostPerMillionTokens") is not None:
                def _per_million(v, fallback=None):
                    try:
                        _fv = float(v if v is not None else fallback or 0)
                        # R19 QA: reject non-finite/negative overrides —
                        # they leak Infinity/NaN into the JSON payload
                        # and kill the whole /api/usage response decode.
                        if not math.isfinite(_fv) or _fv < 0:
                            return 0.0
                        return _fv / 1e6
                    except (TypeError, ValueError, OverflowError):
                        return 0.0
                bits["priceOverrides"][str(mk)] = {
                    "input": _per_million(mv.get("inputCostPerMillionTokens")),
                    "output": _per_million(mv.get("outputCostPerMillionTokens")),
                    "cacheRead": _per_million(mv.get("cacheReadCostPerMillionTokens"),
                                              mv.get("inputCostPerMillionTokens")),
                    "cacheWrite": _per_million(mv.get("cacheWriteCostPerMillionTokens"),
                                               mv.get("inputCostPerMillionTokens"))}
    prefs = s.get("providerModelPreferences") or {}
    if isinstance(prefs, dict):
        for iid, pref in prefs.items():
            if isinstance(pref, dict):
                bits["preferences"][iid] = {
                    "hiddenModels": [m for m in (pref.get("hiddenModels") or []) if isinstance(m, str)],
                    "favoriteModels": [m for m in (pref.get("favoriteModels") or []) if isinstance(m, str)],
                    "modelOrder": [m for m in (pref.get("modelOrder") or []) if isinstance(m, str)],
                }
    return bits

from functools import lru_cache as _lru_cache

@_lru_cache(maxsize=512)
def _model_pretty_name(model):
    # Human display name for a model id, like T3's picker shows
    # ("Muse Ember 1.1", "GPT 6.3 Astra", "Claude Opus 5.5") instead of
    # the raw provider/path id. Provider-route prefixes are dropped;
    # the rest is split on -_/. and title-cased per word, preserving
    # version numbers ("1.1", "4.1") and known acronyms (GPT, GLM).
    s = (model or "").strip()
    if not s:
        return ""
    # Drop route prefixes: keep only the last segment
    # ("ember-go/muse-ember-1.1-free" -> "muse-ember-1.1-free").
    if "/" in s:
        s = s.rsplit("/", 1)[-1]
    s = s.replace("_", "-")
    known = {"gpt": "GPT", "llm": "LLM", "api": "API", "mini": "Mini"}
    out = []
    parts = [p for p in re.split(r"[-\s]+", s) if p]
    # T3 picker name drops the trailing seat suffix ("... Free").
    if parts and parts[-1].lower() == "free":
        parts = parts[:-1]
    for part in parts:
        low = part.lower()
        if re.fullmatch(r"[0-9][0-9.\-]*", part) or re.fullmatch(r"v[0-9].*", low):
            out.append(part if not low.startswith("v") else "v" + part[1:])
        elif low in known:
            out.append(known[low])
        elif part.isupper() and len(part) <= 4:
            out.append(part)
        else:
            out.append(part[:1].upper() + part[1:].lower())
    pretty = " ".join(out)
    return pretty


def _truncate(s, n):
    s = "" if s is None else str(s)
    if len(s) <= n:
        return s
    cut = s[:n]
    # Don't orphan combining marks at the cut point.
    while cut and 0x300 <= ord(cut[-1]) <= 0x36F:
        cut = cut[:-1]
    return cut + "..."

# Digit/punctuation super/subscripts are in KOReader's core fonts; letter
# forms (ᵃ ₓ ...) risk tofu, so unmapped letters keep readable ^x/_x forms.
_SUP = {"0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶",
        "7": "⁷", "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽",
        ")": "⁾"}
_SUB = {"0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆",
        "7": "₇", "8": "₈", "9": "₉", "+": "₊", "-": "₋", "=": "₌", "(": "₍",
        ")": "₎"}
_TEX_SYMBOLS = {
    "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε",
    "zeta": "ζ", "eta": "η", "theta": "θ", "iota": "ι", "kappa": "κ",
    "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ",
    "sigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ", "chi": "χ",
    "psi": "ψ", "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ",
    "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ",
    "Psi": "Ψ", "Omega": "Ω", "infty": "∞", "partial": "∂", "nabla": "∇",
    "cdot": "·", "times": "×", "div": "÷", "pm": "±", "mp": "∓",
    "le": "≤", "ge": "≥", "neq": "≠", "approx": "≈", "equiv": "≡",
    "propto": "∝", "sim": "∼", "rightarrow": "→", "leftarrow": "←",
    "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔",
    "to": "→", "gets": "←", "in": "∈", "notin": "∉", "subset": "⊂",
    "supset": "⊃", "cup": "∪", "cap": "∩", "emptyset": "∅", "forall": "∀",
    "exists": "∃", "angle": "∠", "circ": "°", "int": "∫", "iint": "∬",
    "sum": "∑", "prod": "∏", "sin": "sin", "cos": "cos", "tan": "tan",
    "sec": "sec", "csc": "csc", "cot": "cot", "log": "log", "ln": "ln",
    "exp": "exp", "lim": "lim", "min": "min", "max": "max", "det": "det",
    "gcd": "gcd", "deg": "deg", "arg": "arg", "dim": "dim",
}
_TEX_WRAP_CMDS = {"text", "mathrm", "mathbf", "mathit", "mathcal", "mathbb",
                  "mathfrak", "boldsymbol", "operatorname", "textbf", "textit"}

def _tex_brace_groups(s, i):
    # Parse consecutive {...} groups starting at i (with nesting).
    groups = []
    n = len(s)
    while i < n and s[i] == "{":
        depth = 0
        j = i
        while j < n:
            if s[j] == "{":
                depth += 1
            elif s[j] == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        if j >= n:
            break
        groups.append(s[i + 1:j])
        i = j + 1
    return groups, i

def _tex_one_arg(s, i):
    # One TeX argument: a {...} group, a \command, or a single character.
    n = len(s)
    j = i
    while j < n and s[j] == " ":
        j += 1
    if j >= n:
        return "", j
    if s[j] == "{":
        groups, ni = _tex_brace_groups(s, j)
        return (groups[0] if groups else ""), ni
    if s[j] == "\\":
        m = re.match(r"[A-Za-z]+", s[j + 1:])
        if m:
            return s[j:j + 1 + len(m.group(0))], j + 1 + len(m.group(0))
        return s[j:j + 2], min(j + 2, n)
    return s[j], j + 1

def _detex_expr(s):
    # Convert one LaTeX math expression to readable plain text for e-ink.
    s = re.sub(r"\\(?:left|right)(?=[\[\(\{|\.\)\]])", "", s)
    s = s.replace("\\{", "{").replace("\\}", "}").replace("\\|", "|")
    s = re.sub(r"\\(?:quad|qquad|enspace|thinspace|medspace|thickspace|,|;|:|!| )", " ", s)
    out = ""
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == "\\" and i + 1 < n:
            if s[i + 1] == "\\":
                # TeX line break -> space (matrices/alignments flatten).
                out += " "
                i += 2
                continue
            m = re.match(r"[A-Za-z]+", s[i + 1:])
            if m:
                cmd = m.group(0)
                j = i + 1 + len(cmd)
                if cmd in ("frac", "dfrac", "tfrac"):
                    groups, ni = _tex_brace_groups(s, j)
                    if len(groups) >= 2:
                        out += "(" + _detex_expr(groups[0]) + ")/(" + _detex_expr(groups[1]) + ")"
                        i = ni
                        continue
                    # Braceless args: \frac12, \frac a b, \frac{x}2
                    a1, k = (groups[0], ni) if groups else _tex_one_arg(s, j)
                    a2, k = _tex_one_arg(s, k)
                    out += "(" + _detex_expr(a1) + ")/(" + _detex_expr(a2) + ")"
                    i = k
                    continue
                if cmd == "sqrt":
                    groups, ni = _tex_brace_groups(s, j)
                    idx = ""
                    if ni < n and s[ni] == "[":
                        k = s.find("]", ni)
                        if k > 0:
                            idx = "".join(_SUP.get(c, "^" + c) for c in s[ni + 1:k])
                            ni = k + 1
                            groups, ni2 = _tex_brace_groups(s, ni)
                            if groups:
                                ni = ni2
                    if groups:
                        out += idx + "√(" + _detex_expr(groups[0]) + ")"
                        i = ni
                        continue
                    out += "√"
                    i = j
                    continue
                if cmd in _TEX_WRAP_CMDS:
                    groups, ni = _tex_brace_groups(s, j)
                    if groups:
                        out += _detex_expr(groups[0])
                        i = ni
                        continue
                    i = j
                    continue
                if cmd == "overline":
                    groups, ni = _tex_brace_groups(s, j)
                    if groups:
                        # Combining overline only marks the last char; drop it.
                        out += _detex_expr(groups[0])
                        i = ni
                        continue
                    i = j
                    continue
                if cmd in _TEX_SYMBOLS:
                    out += _TEX_SYMBOLS[cmd]
                    i = j
                    continue
                # Unknown command: keep the name readable instead of gluing
                # it to following text (\binom{n}{k} -> "binom n k").
                groups, ni = _tex_brace_groups(s, j)
                if groups:
                    out += cmd + " " + " ".join(_detex_expr(g) for g in groups)
                    i = ni
                else:
                    out += cmd
                    i = j
                continue
            out += s[i + 1] if i + 1 < n else ""
            i += 2
            continue
        if ch in "^_":
            table = _SUP if ch == "^" else _SUB
            if i + 1 < n and s[i + 1] == "{":
                groups, ni = _tex_brace_groups(s, i + 1)
                body = _detex_expr(groups[0]) if groups else ""
                out += "".join(table.get(c, ch + c) for c in body)
                i = ni
                continue
            if i + 1 < n and s[i + 1] == "\\":
                m = re.match(r"[A-Za-z]+", s[i + 2:])
                if m:
                    sym = _TEX_SYMBOLS.get(m.group(0), m.group(0))
                    out += ch + sym
                    i = i + 2 + len(m.group(0))
                    continue
            if i + 1 < n:
                c = s[i + 1]
                out += table.get(c, ch + c)
                i += 2
                continue
            out += ch
            i += 1
            continue
        if ch == "{" or ch == "}":
            i += 1
            continue
        out += ch
        i += 1
    return out

def _looks_math(body):
    return ("\\" in body or "^" in body or "_{" in body or "^{" in body
            or re.search(r"\w_\w", body) is not None
            or re.search(r"\d\s*[-+*/=<>]", body) is not None)

def _detex(s):
    # Math delimiters -> plain text. Display math always converts; inline
    # $...$ only when the content looks like math (protects shell $VARS and
    # currency). Scanner (not regex pairing): a declined span only consumes
    # its opening $, so a following $ can still open its own span.
    # Cheap-out (hill-climb): every conversion below needs $ or \, so
    # plain prose skips all three passes untouched.
    if "$" not in s and "\\" not in s:
        return s
    def _disp(m):
        return _detex_expr(m.group(1))
    s = re.sub(r"\$\$(.+?)\$\$", _disp, s, flags=re.S)
    s = re.sub(r"\\\[(.+?)\\\]", _disp, s, flags=re.S)
    s = re.sub(r"\\\((.+?)\\\)", _disp, s, flags=re.S)

    out = []
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == "\\" and i + 1 < n and s[i + 1] == "$":
            out.append("$")
            i += 2
            continue
        if ch == "$":
            # Find the next unescaped $ on the same line (<=160 chars).
            j = i + 1
            closer = -1
            while j < n and s[j] != "\n" and j - i <= 160:
                if s[j] == "\\" and j + 1 < n and s[j + 1] == "$":
                    j += 2
                    continue
                if s[j] == "$":
                    closer = j
                    break
                j += 1
            if closer > i + 1:
                body = s[i + 1:closer]
                prev = out[-1][-1] if out and out[-1] else ""
                letter_formula = (prev.isalpha() and len(body) <= 4
                                  and re.fullmatch(r"[0-9A-Za-z_]+", body) is not None
                                  and any(c.isalnum() for c in body))
                # Currency guard: "$5 and $10" / "$5 = $10" must not pair up.
                currency = (re.match(r"\s*\d", body) is not None
                            and re.search(r"\s", body) is not None)
                if (not currency and _looks_math(body)) or letter_formula:
                    out.append(_detex_expr(body))
                    i = closer + 1
                    continue
            out.append("$")
            i += 1
            continue
        out.append(ch)
        i += 1
    s = "".join(out)

    # Bare TeX (no delimiters): only lines with structural commands, and
    # never lines that look like Windows paths (C:\... would mangle).
    _strong = ("\\frac", "\\dfrac", "\\tfrac", "\\sqrt", "\\int", "\\iint",
               "\\sum", "\\prod", "\\lim")
    lines = s.split("\n")
    for li, line in enumerate(lines):
        if re.search(r"[A-Za-z]:\\", line):
            continue
        if any(tok in line for tok in _strong):
            lines[li] = _detex_expr(line)
    return "\n".join(lines)

def _table_cells(row):
    # Split on unescaped pipes; \| stays a literal pipe inside the cell.
    s = row.strip()
    cells = []
    cur = []
    k = 0
    while k < len(s):
        c = s[k]
        if c == "\\" and k + 1 < len(s) and s[k + 1] == "|":
            cur.append("|")
            k += 2
            continue
        if c == "|":
            cells.append("".join(cur))
            k += 1
            cur = []
            continue
        cur.append(c)
        k += 1
    cells.append("".join(cur))
    cells = [c.strip() for c in cells]
    if s.startswith("|") and cells and cells[0] == "":
        cells = cells[1:]
    if s.endswith("|") and cells and cells[-1] == "":
        cells = cells[:-1]
    return cells

def _is_table_sep(row):
    cells = _table_cells(row)
    return bool(cells) and all(re.fullmatch(r":?-{1,}:?", c) for c in cells)

def _md_tables(s):
    # Markdown tables -> one "cell · cell" text line per row (e-ink friendly).
    # Requires a header row plus a separator row with the same cell count,
    # so prose that merely contains pipes/dashes is left alone.
    # R13 (device-verified): rows are blank-line separated so the plugin
    # keeps them as distinct paragraphs instead of reflowing the whole
    # table into one paragraph.
    lines = s.split("\n")
    out = []
    i = 0
    while i < len(lines):
        if "|" in lines[i] and i + 1 < len(lines) and _is_table_sep(lines[i + 1]):
            head = _table_cells(lines[i])
            sep = _table_cells(lines[i + 1])
            if head and len(head) == len(sep):
                out.append(" · ".join(head))
                i += 2
                while (i < len(lines) and "|" in lines[i] and lines[i].strip()
                       and not _is_table_sep(lines[i])):
                    out.append("")
                    out.append(" · ".join(_table_cells(lines[i])))
                    i += 1
                continue
        out.append(lines[i])
        i += 1
    return "\n".join(out)

def _strip_markdown(s, render_bold=True, links=None):
    # E-ink shows raw text: drop markdown signaling (links/headings
    # markers) so replies read clean, keeping the words themselves.
    # Bold is RENDERED like T3: **__text__** becomes KOReader
    # TextBoxWidget PTF bold markers (\ufff2/\ufff3, activated by the
    # plugin prepending \ufff1), so bold words actually look bold.
    # Italics have no e-ink inline equivalent: markers drop, words stay.
    # render_bold=False (user's own messages) flattens bold to plain.
    # Code spans are placeholder-protected so $-math, ** operators, pipes
    # and braces inside code survive untouched; restored verbatim at the end.
    # HTML stripping whitelists tag names so comparisons (a < b, generics)
    # are not eaten. LaTeX becomes readable plain text; tables one line/row.
    s = "" if s is None else str(s)
    _code_spans = []

    def _protect(text, kind="inline"):
        # kind: "fence" restores 4-space indented (code block);
        # "inline" restores wrapped in U+FFF4/U+FFF5 markers so the
        # plugin word-flows it in the mono face (R14, device feedback:
        # inline code was indistinguishable from prose).
        _code_spans.append((kind, text))
        return "\ue000%d\ue001" % (len(_code_spans) - 1)

    s = re.sub(r"```[^\n]*\n?(.*?)(?:```|\Z)",
               lambda m: _protect("\n".join("    " + ln if ln.strip() else ln
                                             for ln in m.group(1).rstrip("\n").split("\n")), "fence"),
               s, flags=re.S)
    # R13: fenced blocks restore 4-space indented so the plugin parses
    # them as code blocks (mono face, breaks kept) instead of prose
    # paragraphs. Inline `code` spans stay unindented.
    s = re.sub(r"`([^`\n]+)`", lambda m: _protect(m.group(1), "inline"), s)
    if links is not None:
        def link(m):
            label, target = m.groups()
            label = re.sub(r"\ue000(\d+)\ue001", lambda x: _code_spans[int(x[1])][1]
                           if int(x[1]) < len(_code_spans) else "", label)
            label = re.sub(r"</?[a-z][^>\n]*>", "", label, flags=re.I)
            label = re.sub(r"(\*\*|__)(?=\S)(.+?)(?<=\S)\1", r"\2", label, flags=re.S)
            label = label.replace("`", "").strip()
            # An optional Markdown title is not part of the local filename.
            target = re.sub(r"""\s+(?:"[^"]*"|'[^']*')$""", "", target.strip()).strip("<>")
            if (target.startswith(("#", "//", "\\")) or
                    re.match(r"(?i)^(?!file:///|attachment://|[a-z]:[/\\])[a-z][\w+.-]*:", target)):
                return label
            # A #fragment or #L10 anchor selects a location inside the file.
            file_target = target.split("#", 1)[0]
            if not file_target:
                return label
            decoded = unquote(file_target)
            links.append({"label": label or re.split(r"[/\\]", decoded)[-1], "path": decoded})
            return "\ue100%d\ue101" % len(links)
        s = re.sub(r"!?\[([^\]\n]*)\]\(((?:[^()\n]|\([^()\n]*\))+)\)", link, s)
    s = re.sub(r"<br\s*/?>", "\n", s, flags=re.I)
    s = re.sub(r"</(?:p|div|li|tr|h[1-6])\s*>", "\n", s, flags=re.I)
    s = re.sub(r"<\/?(?:p|div|li|tr|td|th|span|b|strong|em|i|a|ul|ol|pre|code"
               r"|table|thead|tbody|blockquote|h[1-6]|section|article|header"
               r"|footer|main|figure|figcaption|small|sub|sup|u|s)"
               r"(?:\s[^>]*)?/?>", "", s, flags=re.I)
    s = re.sub(r"<(?:hr|img)(?:\s[^>]*)?/?>", "", s, flags=re.I)
    s = _md_tables(s)
    if render_bold:
        s = re.sub(r"\*\*(?=\S)(.+?)(?<=\S)\*\*", "￲\\1￳", s, flags=re.S)
        s = re.sub(r"__(?=\S)(.+?)(?<=\S)__", "￲\\1￳", s, flags=re.S)
    else:
        s = re.sub(r"\*\*(?=\S)(.+?)(?<=\S)\*\*", r"\1", s, flags=re.S)
        s = re.sub(r"__(?=\S)(.+?)(?<=\S)__", r"\1", s, flags=re.S)
    # R14e (device-verified): "**bold italic**, `inline code`," showed
    # a gap before the comma after the code span. The placeholder
    # (\ue000N\ue001) counts as \S, so later bold spans grew to swallow
    # the comma after a placeholder. Re-emit any punctuation a bold
    # span picked up AFTER its closing placeholder outside the markers.
    def _trim_bold_punct(m):
        body = m.group(1)
        pm = re.search(r"\ue000(\d+)\ue001([,.!?;:]+)$", body)
        if pm and int(pm.group(1)) < len(_code_spans):
            return "￲" + body[:pm.start()] + "￳" + pm.group(2)
        return m.group(0)
    s = re.sub(r"￲(.+?)￳", _trim_bold_punct, s, flags=re.S)
    # Single-marker italics: word-boundary guarded so snake_case and
    # multiplication/glob expressions survive untouched.
    s = re.sub(r"(?<![\w*])\*(\S(?:[^*\n]*?\S)?)\*(?![\w*])", r"\1", s)
    s = re.sub(r"(?<![\w])_([^_\n]+?)_(?![\w])", r"\1", s)
    s = re.sub(r"~~(?=\S)(.+?)(?<=\S)~~", r"\1", s, flags=re.S)
    s = re.sub(r"==(?=\S)(.+?)(?<=\S)==", r"\1", s, flags=re.S)
    s = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", s)
    # Headings render bold (T3-style emphasis), no longer shouted.
    # The heading level rides inside the markers (ON + hashes + text
    # + OFF) so the plugin can size h1-h6 like T3 instead of one size.
    # R13: user messages keep heading encoding too (sized, not bold-
    # flattened) so own headings scan like T3; only inline **bold**
    # flattens for user text.
    s = re.sub(r"(?m)^\s{0,3}(#{1,6})\s+(.*)$",
               lambda m: "￲" + m.group(1) + m.group(2).strip() + "￳", s)
    s = _detex(s)

    def _restore(m):
        idx = int(m.group(1))
        if not (0 <= idx < len(_code_spans)):
            return m.group(0)
        kind, text = _code_spans[idx]
        if kind == "inline":
            return "\ufff4" + text + "\ufff5"
        return text

    s = re.sub(r"\ue000(\d+)\ue001", _restore, s)
    return s

def _clean_detail(s, limit=400):
    # Tool outputs can embed base64 image/file blobs; e-ink shows only noise.
    # High threshold so long hashes/URLs/minified code are not clobbered.
    s = "" if s is None else str(s)
    s = re.sub(r"[A-Za-z0-9+/]{240,}={0,2}", "[binary omitted]", s)
    return _truncate(s, limit)

def _item_timing(p):
    # startedAt/completedAt (trimmed to seconds) ride along so the plugin
    # can label collapsed work runs "Worked for 50s" like T3.
    out = {}
    if isinstance(p, dict):
        for f in ("startedAt", "completedAt"):
            v = p.get(f)
            if isinstance(v, str) and len(v) >= 19:
                out[f] = v[:19]
    return out

_summarize_cache = {}

def _summarize_memo(typ, status, payload_json):
    # R20 cleanup: parse + memo lookup shared by _thread_turn_items
    # and _live_activity (was duplicated, and the live path parsed
    # JSON before the cache check so hits still paid the parse).
    # Returns a COPY (or None) so callers can't mutate the cache.
    _mk = (typ, status, payload_json or "")
    _hit = _summarize_cache.get(_mk)
    if _hit is not None:
        return dict(_hit) if _hit else None
    item = _summarize_item(typ, status, _loads_dict(payload_json))
    if len(_summarize_cache) >= 512:
        _summarize_cache.clear()
    _summarize_cache[_mk] = item
    return dict(item) if item else None

def _prompt_digest(text):
    return hashlib.sha256(text.strip().encode("utf-8")).hexdigest()[:24]


def _disambiguate_link_labels(links):
    """Keep duplicate basenames distinct like T3's fileLinkLabel."""
    groups = {}
    for link in links:
        path = link.get("path")
        if not path:
            continue
        base = re.split(r"[/\\]", path.split("#", 1)[0].split("?", 1)[0])[-1]
        if not link.get("label") or link["label"].strip().lower() == base.lower():
            groups.setdefault(base, []).append(link)
    for base, group in groups.items():
        if len(group) < 2:
            continue
        parents = []
        for link in group:
            target = link["path"].split("#", 1)[0].split("?", 1)[0]
            parents.append([s for s in re.split(r"[/\\]", target) if s][:-1])
        counts = {}
        for segments in parents:
            for depth in range(1, len(segments) + 1):
                suffix = "/".join(segments[-depth:])
                counts[suffix] = counts.get(suffix, 0) + 1
        for link, segments in zip(group, parents):
            if not segments:
                continue
            depth = len(segments)
            for candidate in range(1, len(segments) + 1):
                if counts["/".join(segments[-candidate:])] == 1:
                    depth = candidate
                    break
            depth = min(len(segments), max(depth, 2))
            link["label"] = base + " · " + "/".join(segments[-depth:])


def _attachment_mentioned(con, tid, name):
    boundary = re.compile(r"(?<![A-Za-z0-9._-])" + re.escape(name)
                          + r"(?![A-Za-z0-9._-])")
    ext = os.path.splitext(name)[1]
    for (payload_json,) in con.execute(
            "SELECT payload_json FROM orchestration_v2_projection_turn_items "
            "WHERE thread_id=? AND type IN ('assistant_message','user_message')",
            (tid,)):
        if not payload_json:
            continue
        try:
            payload = json.loads(payload_json)
        except ValueError:
            continue
        text = payload.get("text")
        if isinstance(text, str) and boundary.search(text):
            return True
        for attachment in (payload.get("attachments") or []):
            if not isinstance(attachment, dict):
                continue
            candidates = {str(attachment.get("id") or ""),
                          str(attachment.get("name") or "")}
            if attachment.get("id") and ext:
                candidates.add(str(attachment["id"]) + ext)
            if any(os.path.basename(c) == name for c in candidates if c):
                return True
    return False


def _summarize_item(typ, status, p):
    # Whitelist summary of one turn item for the e-ink thread view.
    # Returns None for items the desktop UI also hides (checkpoints).
    if typ == "checkpoint":
        return None
    if typ in ("user_message", "assistant_message"):
        # Slice BEFORE the (regex-heavy) markdown strip: real payloads
        # run to ~1MB, and the e-ink view shows screenfuls anyway.
        raw_text = str(p.get("text") or "")
        links = []
        text = _strip_markdown(raw_text[:20000], links=links if typ == "assistant_message" else None,
                               render_bold=(typ != "user_message"))
        if len(raw_text) > 20000:
            text += "\n[message truncated for Kindle]"
        if not text.strip():
            return None
        item = {"kind": "user" if typ == "user_message" else "assistant", "text": text}
        if links:
            _disambiguate_link_labels(links)
            item["links"] = links
        if typ == "user_message":
            item["promptDigest"] = _prompt_digest(raw_text)
        item.update(_item_timing(p))
        for _f in ("phase", "delivery", "runId", "inputIntent"):
            if p.get(_f):
                item[_f] = p.get(_f)
        return item
    if typ == "command_execution":
        ctitle = _truncate(p.get("input") or "(command)", 400)
        exit_code = p.get("exitCode")
        if exit_code not in (None, 0, "0"):
            ctitle += f" (exit {exit_code})"
        item = {"kind": "command", "title": ctitle,
                "detail": _clean_detail(str(p.get("output") or "")[:4000], 1200)}
    elif typ == "dynamic_tool":
        item = {"kind": "tool",
                "title": _truncate(_strip_markdown(p.get("title") or p.get("toolName") or "Tool"), 300),
                "detail": _clean_detail(_strip_markdown(str(p.get("output") or "")[:4000]), 800)}
        if p.get("toolName"):
            item["tool"] = str(p.get("toolName"))
    elif typ == "file_change":
        fname = str(p.get("fileName") or "")
        item = {"kind": "file",
                "title": "Edited " + _truncate(fname or "file", 200),
                "detail": _clean_detail(str(p.get("newStr") or "")[:4000], 800)}
    elif typ == "file_search":
        item = {"kind": "tool",
                "title": _truncate(p.get("title") or ("Searched " + str(p.get("pattern") or "")), 300)}
    elif typ == "web_search":
        pats = ", ".join(str(x) for x in (p.get("patterns") or []))
        item = {"kind": "tool", "title": _truncate("Web search: " + pats, 300)}
    elif typ == "error":
        failure = p.get("failure") if isinstance(p.get("failure"), dict) else {}
        item = {"kind": "error",
                "title": _truncate(p.get("title") or "Error", 200),
                "detail": _truncate(failure.get("message") or "", 400)}
    elif typ == "reasoning":
        item = {"kind": "tool", "title": "Thinking",
                "detail": _truncate(_strip_markdown(str(p.get("text") or "")[:2000]), 400)}
    elif typ == "subagent":
        sub_detail = p.get("prompt") or p.get("result") or p.get("summary") or ""
        item = {"kind": "subagent",
                "title": _truncate("Subagent: " + str(p.get("title") or "Subagent"), 200),
                "detail": _truncate(_strip_markdown(str(sub_detail)[:4000]), 300)}
        child_tid = p.get("childThreadId") or p.get("child_thread_id")
        if child_tid:
            item["childThreadId"] = str(child_tid)
    elif typ == "todo_list":
        steps = []
        for s in (p.get("todos") or p.get("items") or p.get("steps") or []):
            if isinstance(s, dict):
                text = str(s.get("text") or s.get("title") or s.get("content") or "")
                if not text:
                    continue
                st = str(s.get("status") or "").lower()
                if st in ("completed", "complete", "done", "finished"):
                    mark = "[x] "
                elif st in ("in_progress", "in-progress", "active", "running", "current"):
                    mark = "[~] "
                elif st in ("pending", "todo", "queued"):
                    mark = "[ ] "
                else:
                    mark = ""
                steps.append(mark + text)
            else:
                steps.append(str(s))
        steps = [s for s in steps if s]
        item = {"kind": "todo", "title": "Plan",
                "detail": _truncate("\n".join(steps) if steps else "Plan updated", 600)}
    elif typ == "approval_request":
        item = {"kind": "approval",
                "title": _truncate("Approval needed: " + str(p.get("prompt") or p.get("title") or "Approval"), 200),
                "detail": _truncate(str(p.get("requestKind") or ""), 100)}
        if p.get("requestId"):
            item["requestId"] = str(p.get("requestId"))
    elif typ == "notification":
        item = {"kind": "notification",
                "title": _truncate(p.get("summary") or p.get("title") or "Notification", 300)}
    elif typ == "user_input_request":
        parts = []
        for q in (p.get("questions") or []):
            if not isinstance(q, dict):
                continue
            chunk = str(q.get("question") or q.get("header") or "")
            labels = [str(o.get("label")) for o in (q.get("options") or [])
                      if isinstance(o, dict) and o.get("label")]
            if labels:
                chunk += "\nOptions: " + " | ".join(labels)
            if chunk:
                parts.append(chunk)
        item = {"kind": "question",
                "title": _truncate(p.get("title") or "Question", 200),
                "detail": _truncate("\n".join(parts), 900)}
        if p.get("requestId"):
            item["requestId"] = str(p.get("requestId"))
    elif typ == "compaction":
        item = {"kind": "notification", "title": "Context compacted",
                "detail": _truncate(_strip_markdown(str(p.get("summary") or p.get("message") or "")), 300)}
    elif typ == "run_interrupt_result":
        msg = str(p.get("message") or "")
        title = str(p.get("title") or "Interrupted")
        item = {"kind": "notification", "title": _truncate(title + (": " + msg if msg else ""), 300)}
    elif typ == "run_interrupt_request":
        msg = str(p.get("message") or "")
        title = str(p.get("title") or typ)
        item = {"kind": "tool", "title": _truncate(title + (": " + msg if msg else ""), 300)}
    else:
        title = p.get("title")
        detail = ""
        for key in ("description", "summary", "text", "message", "prompt", "command"):
            v = p.get(key)
            if isinstance(v, str) and v.strip():
                detail = _truncate(_strip_markdown(v), 600)
                break
        if not title and not detail:
            return None
        human = str(title or typ.replace("_", " "))
        if p.get("needsUserAction") is True:
            human += " (needs your attention)"
        item = {"kind": "tool", "title": _truncate(human, 300)}
        if detail:
            item["detail"] = detail
    if status and status != "completed":
        item["status"] = str(status)
    item.update(_item_timing(p))
    if p.get("runId"):
        # Work-items carry runId too so the plugin can key fold state
        # by (thread, run) instead of second-truncated timestamps.
        item["runId"] = str(p.get("runId"))
    return item

def _thread_turn_items(tid, req_page, _con=None):
    # Summarized items for ONE turn segment (a user prompt plus the work
    # and answer that follow it), fetched by SQL ordinal range. Pages
    # count segments, oldest first; req_page past the end (the plugin's
    # no-page default) means the last turn. This is the fast path for
    # opening a chat: a 3000-item thread summaries ~one turn, not all of
    # it, and the prompt+answer land on screen together like T3.
    seg_truncated = False
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            total = con.execute(
                "SELECT COUNT(*) FROM orchestration_v2_projection_turn_items "
                "WHERE thread_id=? AND type!='checkpoint'", (tid,)).fetchone()[0]
            # Steered/promoted messages stay INSIDE the running turn's
            # segment (T3 continuation), they do not start a new page.
            user_ords = [r[0] for r in con.execute(
                "SELECT ordinal FROM orchestration_v2_projection_turn_items "
                "WHERE thread_id=? AND type='user_message' "
                "AND COALESCE(json_extract(payload_json,'$.inputIntent'),'') "
                "NOT IN ('steer','promoted_queued_to_steer') "
                "ORDER BY ordinal ASC", (tid,))]
            first_ord = con.execute(
                "SELECT MIN(ordinal) FROM orchestration_v2_projection_turn_items "
                "WHERE thread_id=?", (tid,)).fetchone()[0]
            if first_ord is None:
                return [], 1, 1, 0, False
            starts = []
            if not user_ords:
                starts.append(None)
            elif first_ord < user_ords[0]:
                # Leading segment only when it holds summable items;
                # a checkpoint-only lead would render as a blank page.
                has_lead = con.execute(
                    "SELECT 1 FROM orchestration_v2_projection_turn_items "
                    "WHERE thread_id=? AND ordinal<? AND type!='checkpoint' LIMIT 1",
                    (tid, user_ords[0])).fetchone()
                if has_lead:
                    starts.append(None)
            starts.extend(user_ords)
            pages = len(starts)
            pno = pages if req_page >= pages else max(1, req_page)
            start = starts[pno - 1]
            if start is None:
                end = user_ords[0] if user_ords else None
            else:
                ui = user_ords.index(start)
                end = user_ords[ui + 1] if ui + 1 < len(user_ords) else None
            sql = ("SELECT type, status, payload_json, ordinal FROM "
                   "orchestration_v2_projection_turn_items WHERE thread_id=?")
            args = [tid]
            if start is not None:
                sql += " AND ordinal>=?"
                args.append(start)
            if end is not None:
                sql += " AND ordinal<?"
                args.append(end)
            # Last page fetches the TAIL of the segment so a >1000-item
            # turn still ends with its final answer on screen instead
            # of silently truncating to the first 1000 rows.
            # Fetch 1001 (R19 QA): exactly-1000 segments are NOT
            # truncated; the extra row only proves overflow exists.
            is_last_seg = (pno == pages)
            sql += " ORDER BY ordinal DESC LIMIT 1001" if is_last_seg else " ORDER BY ordinal ASC LIMIT 1001"
            fetched = con.execute(sql, args).fetchall()
            seg_truncated = len(fetched) > 1000
            if seg_truncated:
                fetched = fetched[:1000]
            if is_last_seg:
                fetched.reverse()
            items = []
            for typ, status, payload_json, ordinal in fetched:
                item = _summarize_memo(typ, status, payload_json)
                if item:
                    # The memoized object may be shared by identical messages.
                    # Tool disclosures also need stable identities as the live tail moves.
                    items.append(dict(item, ordinal=ordinal))
        finally:
            con.close() if _own_con else None
    except Exception as _seg_err:
        # R19 QA: never masquerade a DB/schema failure as an empty
        # thread. Raise so api_thread answers an honest error the
        # plugin can show, instead of "(no messages on this page)".
        sys.stderr.write("[%s turn-items-failed] %s\n"
                         % (time.strftime("%H:%M:%S"), type(_seg_err).__name__))
        raise
    return items, pno, pages, int(total or 0), seg_truncated

def _db_thread_header(tid, _con=None, _run_status=None):
    # Thread header fields from the projection DB row (fast path; the CLI
    # `thread show` spawn is the fallback in api_thread). Returns a
    # CLI-show-shaped dict, or None when the thread is not in the DB.
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            row = con.execute(
                "SELECT title, project_id, provider_instance_id, updated_at, "
                "payload_json, deleted_at FROM orchestration_v2_projection_threads "
                "WHERE thread_id=?", (tid,)).fetchone()
            if not row or row[5] is not None:
                return None
            # Latest run status: caller may pass the value _thread_live
            # already fetched on this connection (identical SQL) to
            # skip a duplicate probe.
            if _run_status is not None:
                lrow = (_run_status,) if _run_status != "" else None
            else:
                lrow = con.execute(
                    "SELECT status FROM orchestration_v2_projection_runs "
                    "WHERE thread_id=? ORDER BY ordinal DESC LIMIT 1", (tid,)).fetchone()
        finally:
            con.close() if _own_con else None
    except Exception:
        return None
    p = _loads_dict(row[4])
    ms = p.get("modelSelection") if isinstance(p.get("modelSelection"), dict) else {}
    lineage = p.get("lineage") if isinstance(p.get("lineage"), dict) else {}
    settled = _settled_of(p)
    snoozed_until = p.get("snoozedUntil") or ""
    return {"group": _thread_group(p.get("group")),
            "title": row[0] or p.get("title") or tid,
            "status": _STATUS_MAP.get((lrow or [""])[0] or "", "completed"),
            "model": ms.get("model") or "",
            "providerInstanceId": row[2] or p.get("providerInstanceId") or "",
            "projectId": row[1] or p.get("projectId") or "",
            "modelSelection": {"options": ms.get("options")
                               if isinstance(ms.get("options"), list) else []},
            "pendingBackgroundTasks": 0,
            "runtimeMode": p.get("runtimeMode") or "",
            "interactionMode": p.get("interactionMode") or "",
            "settled": settled, "snoozed": bool(snoozed_until),
            "snoozedUntil": snoozed_until, "pinned": bool(p.get("pinnedAt")),
            "updatedAt": row[3] or p.get("updatedAt") or "",
            "parentThreadId": lineage.get("parentThreadId") or "",
            "autoSettle": p.get("autoSettleDisabledAt") is None,
            "activeRunId": "", "itemCount": 0}

def _elapsed_suffix(p):
    # " (12s)" / " (3m)" from a turn item's startedAt, for live activity text.
    dt = parse_iso(p.get("startedAt")) if isinstance(p, dict) else None
    if dt is None:
        return ""
    secs = int((datetime.now(timezone.utc) - dt).total_seconds())
    if secs < 5 or secs >= 3600:
        return ""
    if secs < 60:
        return f" ({secs}s)"
    return f" ({secs // 60}m)"

def _live_activity(tid, timeout=3, _con=None):
    # Human activity for a running thread from its latest meaningful turn
    # item: ("Running: <cmd>", "command"), ("Thinking", "thinking"), ...
    # Poll-path callers pass a short timeout so the whole /live response
    # stays inside the plugin's 3s budget. _con threads the caller's
    # shared connection (fresh-con first-touch was ~45% of /live cost).
    _own_con = _con is None
    try:
        con = _con if _con is not None else sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=timeout)
        try:
            rows = con.execute(
                "SELECT type, status, payload_json FROM orchestration_v2_projection_turn_items "
                "WHERE thread_id=? ORDER BY ordinal DESC LIMIT 8", (tid,)).fetchall()
        finally:
            con.close() if _own_con else None
    except Exception:
        return "", ""
    if rows and rows[0][0] == "user_message":
        # Agent hasn't produced anything for the newest prompt yet; reporting
        # the previous turn's last tool call would be wrong.
        return "Thinking", "thinking"
    for typ, status, payload in rows:
        if typ in ("checkpoint", "notification", "system_notice", "compaction", "user_message"):
            continue
        if typ == "reasoning":
            return "Thinking" + _elapsed_suffix(_loads_dict(payload)), "thinking"
        if typ == "user_input_request":
            return "Needs input", "question"
        # Shared memo (R20): the live poll re-summarizes the newest
        # items every 2-3s; _summarize_memo parses only on a miss and
        # returns a copy so the cached dict can't be mutated below.
        # command/file branches below need startedAt/fileName from the
        # raw payload; parse once here (these two kinds are the hot
        # live path, and the parse is small next to the poll budget).
        item = _summarize_memo(typ, status, payload)
        p = _loads_dict(payload) if typ in ("command_execution", "file_change") else {}
        if not item:
            continue
        kind = item.get("kind") or "tool"
        if typ == "command_execution":
            return _truncate("Running: " + str(item.get("title") or "command"), 60) + _elapsed_suffix(p), "command"
        if typ == "file_change":
            base = str(p.get("fileName") or "file").replace("\\", "/").split("/")[-1]
            return "Editing " + _truncate(base, 40) + _elapsed_suffix(p), "file"
        if typ in ("background_task", "monitor"):
            return _truncate("Background: " + str(item.get("title") or typ), 50), "tool"
        if typ == "file_search":
            return _truncate(str(item.get("title") or "Searching files"), 50), "search"
        if typ == "web_search":
            return _truncate(str(item.get("title") or "Searching web"), 50), "search"
        if typ == "dynamic_tool":
            return _truncate(str(item.get("title") or item.get("tool") or "tool"), 50), "tool"
        if kind == "assistant":
            return "Writing reply", "writing"
        if typ == "subagent":
            return _truncate(str(item.get("title") or "Subagent working"), 50), "tool"
        if kind == "error":
            return "Error", "error"
        if kind == "file":
            return "Editing files", "file"
        return _truncate(str(item.get("title") or kind), 50), kind
    return "Thinking", "thinking"

_last_sync_seq = [0]

def _sync_seq():
    # Canonical global projection sequence: one PK lookup (~0.1ms). Every
    # projected event (incl. in-place streaming updates) advances it.
    # Full scans like MAX(updated_at) on turn_items (~20s) must never be
    # used in a poll path. On a transient DB error, return the last
    # good value (stale-but-monotonic) instead of blanking the version,
    # which the plugin reads as a fetch failure.
    # NOTE: fresh connect per call is deliberate — ThreadingHTTPServer
    # spawns a thread per request, so thread-local pooling would never
    # reuse a connection (verified by audit; a shared connection would
    # need locking to save ~1.6ms).
    try:
        con = _ro(1)
        try:
            row = con.execute(
                "SELECT last_sequence FROM orchestration_v2_projection_metadata "
                "WHERE projection_name='thread-projections'").fetchone()
            seq = int(row[0]) if row and row[0] is not None else 0
            if seq:
                _last_sync_seq[0] = seq
            return seq or _last_sync_seq[0]
        finally:
            con.close()
    except Exception:
        return _last_sync_seq[0]

def _pending_requests(tid, _con=None):
    # Pending approvals/questions for one thread. The runtime_requests rows
    # carry status/kind only; prompt/questions live on the matching
    # approval_request / user_input_request turn items (joined by requestId).
    out = []
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            rows = con.execute(
                "SELECT runtime_request_id, kind, created_at, payload_json "
                "FROM orchestration_v2_projection_runtime_requests "
                "WHERE thread_id=? AND status='pending' ORDER BY created_at", (tid,)).fetchall()
            if not rows:
                return out
            # One bounded pass over recent request items (newest first),
            # mapped by requestId: the old per-request json_extract query
            # rescanned the thread's whole item history per pending row.
            item_by_req = {}
            want_ids = {r[0] for r in rows}
            for (ipayload,) in con.execute(
                    "SELECT payload_json FROM orchestration_v2_projection_turn_items "
                    "WHERE thread_id=? AND type IN ('approval_request','user_input_request') "
                    "ORDER BY ordinal DESC LIMIT 200", (tid,)).fetchall():
                ip = _loads_dict(ipayload)
                rid_ip = ip.get("requestId")
                if rid_ip in want_ids and rid_ip not in item_by_req:
                    item_by_req[rid_ip] = ip
            for rid, kind, created, payload_json in rows:
                item = item_by_req.get(rid) or {}
                is_question = (kind == "user_input")
                out.append({
                    "requestId": rid,
                    "kind": "question" if is_question else "approval",
                    "kindRaw": kind or "",
                    "title": item.get("title") or ("Question" if is_question else "Approval needed"),
                    "prompt": str(item.get("prompt") or "")[:2000],
                    "questions": item.get("questions") or [],
                    "requestKind": item.get("requestKind") or kind or "",
                    "createdAt": created or item.get("startedAt") or ""})
        finally:
            con.close() if _own_con else None
    except Exception as _pend_err:
        # R19 QA: a DB failure here silently hid pending approvals
        # ("Needs you" strip + button vanished). Log and re-raise so
        # callers fail honestly instead of rendering "nothing pending".
        sys.stderr.write("[%s pending-requests-failed] %s\n"
                         % (time.strftime("%H:%M:%S"), type(_pend_err).__name__))
        raise
    return out

def _thread_children(tid):
    # Direct children (subagents) of one thread, newest first. Targeted
    # query: scanning the sidebar list could never match on the DB list
    # source, which only contains top-level threads.
    out = []
    total = 0
    try:
        con = _ro(3)
        try:
            rows = con.execute(
                "SELECT thread_id, title, provider_instance_id, updated_at, payload_json "
                "FROM orchestration_v2_projection_threads "
                "WHERE deleted_at IS NULL AND archived_at IS NULL "
                "AND json_extract(payload_json,'$.lineage.parentThreadId')=? "
                "ORDER BY updated_at DESC LIMIT 50", (tid,)).fetchall()
            # Total count: json_extract full scan (~60ms under load) —
            # cached 60s separately; it only feeds the plugin's
            # "+N more" label, which can lag a minute harmlessly.
            def _count_children():
                crow = con.execute(
                    "SELECT COUNT(*) FROM orchestration_v2_projection_threads "
                    "WHERE deleted_at IS NULL AND archived_at IS NULL "
                    "AND json_extract(payload_json,'$.lineage.parentThreadId')=?",
                    (tid,)).fetchone()
                return int(crow[0]) if crow else len(rows)
            total = cached(f"childcount:{tid}", 60, _count_children)
        finally:
            con.close()
    except Exception:
        return out, total
    now = datetime.now(timezone.utc)
    # One shared connection for all per-child live lookups (was a
    # connect + 6 queries per child, ~300ms on a 50-child thread).
    try:
        live_con = _ro(3)
    except Exception:
        live_con = None
    for ctid, title, inst_id, updated_at, payload_json in rows:
        p = _loads_dict(payload_json)
        ms = p.get("modelSelection") if isinstance(p.get("modelSelection"), dict) else {}
        lv = _thread_live(ctid, _con=live_con, activity_timeout=10) if live_con is not None else _thread_live(ctid)
        _rs = lv.get("runStatus") or ""
        _cstatus = ("running" if lv.get("running")
                    else ("failed" if _rs in ("failed", "error") else "completed"))
        out.append({
            "threadId": ctid, "title": title or p.get("title") or "",
            "status": _cstatus,
            "model": ms.get("model") or "",
            "providerInstanceId": inst_id or "",
            "running": bool(lv.get("running")),
            "waitingForInput": bool(lv.get("waitingForInput")),
            "activity": lv.get("activity") or "",
            "activityKind": lv.get("activityKind") or "",
            "pendingBackgroundTasks": 0,
            "ageLabel": age_label(updated_at or p.get("updatedAt") or "", now),
            "section": "working" if lv.get("running") else "active"})
    if live_con is not None:
        live_con.close()
    return out, total

def _queued_count(tid, _con=None):
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            row = con.execute(
                "SELECT COUNT(*) FROM orchestration_v2_projection_runs "
                "WHERE thread_id=? AND status='queued'", (tid,)).fetchone()
            return int(row[0]) if row else 0
        finally:
            con.close() if _own_con else None
    except Exception:
        return 0

def _latest_active_run(tid, _con=None, *, strict=False):
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            row = con.execute(
                "SELECT run_id FROM orchestration_v2_projection_runs "
                "WHERE thread_id=? AND status IN ('running','preparing','starting','waiting') "
                "ORDER BY ordinal DESC LIMIT 1", (tid,)).fetchone()
            return row[0] if row else ""
        finally:
            con.close() if _own_con else None
    except Exception:
        if strict:
            raise
        return ""

def _queued_runs(tid, _con=None):
    # Queued runs for the thread view queue menu. Text lives on the run's
    # user_message turn item (matched by runId); position from the run
    # payload's queuePosition, falling back to ordinal order.
    out = []
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            rows = con.execute(
                "SELECT run_id, payload_json FROM orchestration_v2_projection_runs "
                "WHERE thread_id=? AND status='queued' ORDER BY ordinal ASC",
                (tid,)).fetchall()
            if not rows:
                return out
            wanted = {run_id for run_id, _ in rows}
            texts = {}
            # Match by run, not the last 25 messages. A held queue can outlive
            # many unrelated turns. Keep the source text for edits, not the
            # Markdown-stripped preview or a shortened copy.
            for (payload_json,) in con.execute(
                    "SELECT payload_json FROM orchestration_v2_projection_turn_items "
                    "WHERE thread_id=? AND type='user_message' ORDER BY ordinal DESC",
                    (tid,)):
                p = _loads_dict(payload_json)
                rid = p.get("runId")
                if rid in wanted and isinstance(p.get("text"), str):
                    texts[rid] = p["text"]
                    wanted.remove(rid)
                    if not wanted:
                        break
            for idx, (run_id, payload_json) in enumerate(rows):
                pos = _loads_dict(payload_json).get("queuePosition")
                full = texts.get(run_id, "")
                out.append({
                    "runId": run_id,
                    "position": pos if type(pos) is int else idx + 1,
                    "text": _truncate(_strip_markdown(full[:1000], render_bold=False), 200),
                    "fullText": full,
                })
            out.sort(key=lambda item: item["position"])
        finally:
            con.close() if _own_con else None
    except Exception:
        return out
    return out

def _waiting_requests(limit=20):
    # Global pending approvals/questions across threads (sidebar inbox).
    out = []
    con = None
    try:
        con = _ro(3)
        rows = con.execute(
            "SELECT r.thread_id, t.title FROM orchestration_v2_projection_runtime_requests r "
            "LEFT JOIN orchestration_v2_projection_threads t ON t.thread_id=r.thread_id "
            "WHERE r.status='pending' AND t.deleted_at IS NULL "
            "AND t.archived_at IS NULL "
            "ORDER BY r.created_at LIMIT 40").fetchall()
    except Exception as _wait_err:
        # R19 QA: a DB failure here used to vanish the whole inbox
        # while rows still said "Approval". Raise so cached_swr keeps
        # serving the previous good inbox (stale beats empty).
        if con is not None:
            con.close()
        raise RuntimeError(f"waiting inbox unavailable: {str(_wait_err)[:160]}") from _wait_err
    seen = []
    titles = {}
    for tid, title in rows:
        if tid not in titles:
            titles[tid] = title or ""
            seen.append(tid)
    try:
        for tid in seen:
            for req in _pending_requests(tid, con):
                entry = dict(req)
                entry["threadId"] = tid
                entry["threadTitle"] = titles.get(tid) or ""
                out.append(entry)
                if len(out) >= limit:
                    return out
        return out
    finally:
        con.close()

def _thread_context(tid, _con=None):
    # Latest cumulative context snapshot (tokenUsage) for a thread:
    # {"usedTokens": N, "maxTokens": M} or {} when no turn reported one.
    try:
        _own_con = _con is None
        con = _con if _con is not None else _ro(3)
        try:
            rows = con.execute(
                "SELECT payload_json FROM orchestration_v2_projection_provider_turns "
                "WHERE thread_id=? ORDER BY started_at DESC LIMIT 25", (tid,)).fetchall()
        finally:
            con.close() if _own_con else None
    except Exception:
        return {}
    for (payload,) in rows:
        p = _loads_dict(payload)
        tu = p.get("tokenUsage") if isinstance(p, dict) else None
        if isinstance(tu, dict) and tu.get("maxTokens"):
            used = tu.get("usedTokens")
            if used is None:
                used = _as_int(tu.get("inputTokens")) + _as_int(tu.get("outputTokens"))
            return {"usedTokens": _as_int(used), "maxTokens": _as_int(tu.get("maxTokens"))}
    return {}

def _thread_live(tid, _con=None, activity_timeout=2):
    # DB-only live state for one thread (no CLI subprocess, no cache):
    # the open-chat poll loop hits this every few seconds. DB errors
    # set "error": True so the plugin can tell a transient failure
    # apart from a genuinely missing thread (exists=False).
    out = {"threadId": tid, "exists": False, "deleted": False, "archived": False,
           "running": False, "waitingForInput": False, "error": False,
           "queuedCount": 0, "pendingCount": 0, "runStatus": "",
           "activity": "", "activityKind": "", "itemCount": 0, "version": ""}
    upd, icount, lord, lupd = "", 0, "", ""
    queued_n = pending = 0
    try:
        # Short busy timeout on the 2-3s poll path: fail fast inside
        # the plugin's 3s poll budget instead of guaranteeing a miss.
        # _con lets batch callers (children list) share one connection
        # instead of paying a connect per child.
        con = _con or _ro(2)
        try:
            row = con.execute(
                "SELECT updated_at, archived_at, deleted_at, json_extract(payload_json,'$.activeProviderThreadId'), "
                "COALESCE(NULLIF(title,''), json_extract(payload_json,'$.title')) "
                "FROM orchestration_v2_projection_threads WHERE thread_id=?", (tid,)).fetchone()
            if not row:
                return out
            out["exists"] = True
            out["title"] = row[4] or tid
            out["archived"] = row[1] is not None
            out["deleted"] = row[2] is not None
            upd = row[0] or ""
            # projection_thread_item_counts no longer exists in this
            # DB (dropped/renamed): count via the turn_items index.
            # Batch mode (_con from the children list) skips the count:
            # per-child COUNTs dominated that path, and the version
            # string already carries latest ordinal/updated_at.
            if _con is None:
                crow = con.execute(
                    "SELECT COUNT(*) FROM orchestration_v2_projection_turn_items "
                    "WHERE thread_id=?", (tid,)).fetchone()
                icount = crow[0] if crow else 0
            lrow = con.execute(
                "SELECT ordinal, updated_at FROM orchestration_v2_projection_turn_items "
                "WHERE thread_id=? ORDER BY ordinal DESC LIMIT 1", (tid,)).fetchone()
            lord = lrow[0] if lrow else ""
            lupd = lrow[1] if lrow else ""
            # One merged runs probe (hill-climb): aggregate counts plus
            # latest status as a scalar subquery — identical predicates,
            # one snapshot instead of two statements.
            rrow = con.execute(
                "SELECT SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END), COUNT(*), "
                "(SELECT status FROM orchestration_v2_projection_runs "
                " WHERE thread_id=? ORDER BY ordinal DESC LIMIT 1) "
                "FROM orchestration_v2_projection_runs "
                "WHERE thread_id=? AND status IN ('queued','preparing','starting','running','waiting')",
                (tid, tid)).fetchone()
            queued_n = int(rrow[0] or 0) if rrow else 0
            running = bool(rrow and rrow[1] > queued_n)
            prow = con.execute(
                "SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests "
                "WHERE thread_id=? AND status='pending'", (tid,)).fetchone()
            pending = prow[0] if prow else 0
            blocked = not pending and _task_wait(con, tid, "running" if running else rrow[2], row[3])[0]
            out.update({"running": running, "waitingForInput": pending > 0, "waitingOnTask": blocked,
                        "pendingCount": pending, "queuedCount": queued_n,
                        "runStatus": (rrow[2] or "") if rrow else "",
                        "itemCount": icount, "updatedAt": upd})
        finally:
            if _con is None:
                con.close()
    except Exception:
        out["error"] = True
        return out
    if out.get("running") or out.get("waitingForInput"):
        act_text, act_kind = _live_activity(
            tid, timeout=activity_timeout,
            _con=con if _con is not None else None)
        out["activity"] = act_text
        out["activityKind"] = act_kind
    # Version covers every displayed field that can change silently:
    # item flow, run/queue counts, archived flip, activity kind/text.
    # icount deliberately EXCLUDED: batch/shared-con mode skips the
    # COUNT (icount=0 in the detail baseline) while standalone /live
    # includes it, so the baseline never matched the first poll and
    # idle threads refetched detail forever. upd/lupd already track
    # item flow.
    out["version"] = "|".join(str(x) for x in
                               (upd, lord, lupd, 1 if out["running"] else 0,
                                pending, queued_n, out.get("runStatus"), out.get("waitingOnTask"), 1 if out["archived"] else 0,
                                out["activityKind"], (out["activity"] or "")[:60],
                                hashlib.sha256(out["title"].encode("utf-8")).hexdigest()[:16]))
    return out

def _search_list():
    # Same visibility and order as the sidebar, without run history, child
    # counts, approvals or provider history on the interactive search path.
    try:
        con = _ro(2)
        try:
            rows = _visible_thread_rows(con)
        finally:
            con.close()
    except sqlite3.OperationalError:
        return _thread_list_source()  # legacy projection
    out = []
    for tid, project, title, provider, stamp, payload in rows:
        obj = _loads_dict(payload)
        selection = obj.get("modelSelection")
        out.append({"threadId": tid, "projectId": project or obj.get("projectId"),
                    "title": title or obj.get("title"),
                    "providerInstanceId": provider or obj.get("providerInstanceId"),
                    "model": selection.get("model") if isinstance(selection, dict) else "",
                    "updatedAt": stamp})
    return out


# RAM only. Cache normalized UTF-8 per thread, never whole tool payloads.
# Keep message boundaries so phrases cannot span two unrelated messages.
_search_bodies = {}
_search_lock = threading.Lock()
_SEARCH_BYTES = 64 * 1024 * 1024


def _message_hits(con, source, versions, needle, active):
    hits = []
    with _search_lock:
        now = time.monotonic()
        for tid in list(_search_bodies):
            if tid not in versions:
                del _search_bodies[tid]
        used = sum(len(entry[1]) for entry in _search_bodies.values())
        for tid, stamp in versions.items():
            runs = active.get(tid, ())
            version = (stamp, tuple(runs))
            entry = _search_bodies.get(tid)
            match = False
            if stamp and entry and entry[0] == version and now - entry[2] < 120:
                match = needle in entry[1]
            else:
                if entry:
                    used -= len(_search_bodies.pop(tid)[1])
                sql = source + "thread_id=?"
                if runs:
                    sql += " AND (run_id IS NULL OR run_id NOT IN (" + ",".join("?" for _ in runs) + "))"
                buf = bytearray() if stamp else None
                for _, text in con.execute(sql, (tid, *runs)):
                    if not isinstance(text, str):
                        continue
                    body = text.casefold().encode("utf-8")
                    match = match or needle in body
                    if buf is not None:
                        if used + len(buf) + len(body) + 1 > _SEARCH_BYTES:
                            buf = None  # still scan, never cache a partial thread
                        else:
                            buf.extend(body)
                            buf.append(255)  # impossible inside a UTF-8 query
                if buf is not None:
                    used += len(buf)
                    _search_bodies[tid] = (version, bytes(buf), now)
            # Keep a streaming answer fresh without re-reading every previous
            # message in a long conversation. A run ending changes the key.
            for run_id in runs:
                if match:
                    break
                for _, text in con.execute(source + "thread_id=? AND run_id=?", (tid, run_id)):
                    if isinstance(text, str) and needle in text.casefold().encode("utf-8"):
                        match = True
                        break
            if match:
                hits.append(tid)
    return hits


def _search_threads(q, *, warm=False):
    # Thread search: title/meta matches (CLI list) + message-content matches
    # (V2 conversation turns), subagents excluded like the main list.
    ql = (q or "").strip().casefold()
    if not ql and not warm:
        return {"threadIds": [], "contentOk": True}
    threads = cached("search-list", 1, _search_list)
    ids = []
    seen = set()
    known = {}

    def add(tid):
        if tid and tid not in seen:
            seen.add(tid)
            ids.append(tid)

    projects = load_projects()
    insts = load_settings_bits()["providerInstances"]
    for t in threads:
        tid = t.get("threadId") or t.get("id") or ""
        if not tid or t.get("parentThreadId"):
            continue
        known[tid] = t.get("updatedAt")
        if warm:
            continue
        _inst = insts.get(t.get("providerInstanceId") or "", {})
        hay = " ".join(str(v or "") for v in (
            t.get("title"), t.get("model"), t.get("providerInstanceId"),
            t.get("projectId"),
            # R19 QA: the plugin's fallback searches the provider
            # DISPLAY name; the server haystack omitted it, so
            # searching "Codex" false-negatived with no fallback.
            _inst.get("displayName") or "",
            _model_pretty_name(t.get("model") or ""))).casefold()
        pname = (projects.get(t.get("projectId") or "") or {}).get("name") or ""
        if ql in hay or ql in pname.casefold():
            add(tid)
    content_ok = True
    try:
        con = _ro(3)
        try:
            # Search user/assistant text only. SQLite lower() is ASCII-only.
            # Restrict the scan to eligible threads before looking at messages
            # so archived threads and subagents cannot crowd out real matches.
            v2 = con.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND "
                "name='orchestration_v2_projection_turn_items'").fetchone()
            active = {}
            if v2:
                # A running answer can change without bumping the thread timestamp.
                # Refresh these few threads even on a warm search.
                try:
                    for tid, run_id in con.execute(
                            "SELECT thread_id, run_id FROM orchestration_v2_projection_runs "
                            "WHERE status IN ('running','starting','preparing','waiting')"):
                        if tid in known and run_id:
                            active.setdefault(tid, []).append(run_id)
                except sqlite3.OperationalError:
                    pass  # older projections may not have a runs table
                source = ("SELECT thread_id, json_extract(payload_json, '$.text') "
                          "FROM orchestration_v2_projection_turn_items "
                          "WHERE type IN ('user_message','assistant_message') AND ")
            else:
                known = dict.fromkeys(known)  # legacy text has no reliable version
                source = "SELECT thread_id, text FROM projection_thread_messages WHERE "
            for tid in _message_hits(con, source, known, ql.encode("utf-8"), active):
                add(tid)
        finally:
            con.close()
    except Exception:
        content_ok = False
    return {"threadIds": ids, "contentOk": content_ok}


# Only ship local asset keys. Provider instance IDs and config values are
# never paths or URLs on the Kindle. T3 calls its Grok Build driver "cursor".
_ICON_DIR = os.path.join(BASE, "agentcompanion.koplugin", "icons")
# Some PC-only installs move the entire plugin directory onto the reader.
try:
    with open(os.path.join(_ICON_DIR, "providers.tsv"), encoding="utf-8") as catalog:
        _ICON_KEYS = {line.split("\t", 1)[0] for line in catalog if "\t" in line}
except OSError:
    _ICON_KEYS = set()
ICON_ALIASES = {"openai": "codex", "claude": "claudeAgent", "grok": "acp-grok-build",
                "gemini-cli": "gemini", "copilot": "acp-github-copilot-cli"}


def provider_icon(driver, instance=None):
    instance = instance or {}
    driver = instance.get("driver") or driver or ""
    if not isinstance(driver, str):
        return "generic"
    if driver == "acpRegistry":
        cfg = instance.get("config") or {}
        if isinstance(cfg, dict):
            if cfg.get("source") == "local":
                cmd = os.path.splitext(os.path.basename(str(cfg.get("commandPath", ""))))[0]
                agent = cmd.lower()
            else:
                agent = str(cfg.get("agentId") or "").strip().lower()
            if agent in ("hermes", "hermes-agent"):
                return "hermes"
            if "acp-" + agent in _ICON_KEYS or (
                    not _ICON_KEYS and re.fullmatch(r"[a-z0-9-]+", agent)):
                return "acp-" + agent
            if not agent and str(instance.get("displayName") or "").lower() == "hermes":
                return "hermes"
        return "acpRegistry"
    key = ICON_ALIASES.get(driver, driver)
    if key in _ICON_KEYS or (not _ICON_KEYS and re.fullmatch(r"[A-Za-z0-9_-]+", key)):
        return key
    if "acp-" + driver in _ICON_KEYS:
        return "acp-" + driver
    return "generic"


def _instance_column(con, table):
    # Older T3 projections only record the driver.
    return "provider_instance_id" if any(
        row[1] == "provider_instance_id" for row in con.execute(f"PRAGMA table_info({table})")
    ) else "NULL"


def _load_thread_providers():
    # tid -> ordered distinct provider drivers that ran in the thread
    # (T3 shows one icon per provider in a chat, in run order).
    out = {}
    try:
        con = _ro(3)
        try:
            instances = load_settings_bits()["providerInstances"]
            iid_col = _instance_column(con, "orchestration_v2_projection_runs")
            cur = con.execute(
                f"SELECT thread_id, provider, {iid_col} AS iid, MIN(ordinal) AS first_ord "
                "FROM orchestration_v2_projection_runs "
                "WHERE provider IS NOT NULL GROUP BY thread_id, provider, iid")
            grouped = {}
            for tid, provider, iid, first_ord in cur.fetchall():
                instance = instances.get(iid) or {}
                key = instance.get("icon") or provider_icon(provider)
                grouped.setdefault(tid, []).append((first_ord or 0, key))
            for tid, lst in grouped.items():
                lst.sort()
                seen = []
                for _, key in lst:
                    if key not in seen:
                        seen.append(key)
                out[tid] = seen
        finally:
            con.close()
    except Exception as _prov_err:
        raise RuntimeError(f"provider map unavailable: {str(_prov_err)[:160]}") from _prov_err
    return out

def load_thread_providers():
    return cached_swr("providersmap", 300, _load_thread_providers, max_stale=3600)

def _as_int(v):
    # R19 QA (usage): one corrupt token field (1e999 -> inf,
    # OverflowError on int()) must not poison the whole usage build,
    # and negatives are clamped to 0 — token counts are never negative.
    try:
        _n = int(v or 0)
    except (TypeError, ValueError, OverflowError):
        return 0
    return _n if _n > 0 else 0

RATES_FILE = os.path.join(USERDATA, "usage-model-rates.json")

def _load_rates():
    # T3's fetched model price document (litellm-style): model id ->
    # per-token costs. Settings price overrides take precedence (handled
    # by the caller via _rate_for).
    rates = {}
    try:
        doc = json.loads(open(RATES_FILE, encoding="utf-8").read()).get("document") or {}
    except Exception:
        return rates
    def _rate_component(v):
        # None = missing (caller defaults). Finite check: a "1e999" /
        # "nan" string must not become inf/NaN costs that break the
        # whole /api/usage JSON encode downstream.
        if v is None:
            return None
        try:
            _fv = float(v)
        except (TypeError, ValueError, OverflowError):
            return None
        return _fv if math.isfinite(_fv) and _fv >= 0 else None
    if isinstance(doc, dict):
        for mk, mv in doc.items():
            if not isinstance(mv, dict) or mv.get("input_cost_per_token") is None:
                continue
            _inp = _rate_component(mv.get("input_cost_per_token"))
            if _inp is None:
                continue
            # Missing cache rates default to the input rate (T3
            # readTokenRates), not zero. An explicit 0 is KEPT (R19 QA:
            # `or _inp` silently billed free cache reads at full price).
            _cr = _rate_component(mv.get("cache_read_input_token_cost"))
            _cw = _rate_component(mv.get("cache_creation_input_token_cost"))
            _out = _rate_component(mv.get("output_cost_per_token"))
            rates[str(mk)] = {
                "input": _inp,
                "output": _out if _out is not None else 0.0,
                "cacheRead": _cr if _cr is not None else _inp,
                "cacheWrite": _cw if _cw is not None else _inp}
    return rates

def _rate_for(model_name, driver, rates, overrides):
    if model_name in overrides:
        return overrides[model_name]
    if "/" in model_name:
        fresh = model_name.split("/", 1)[1]
        if fresh in overrides:
            return overrides[fresh]
    if model_name in rates:
        return rates[model_name]
    if "/" in model_name:
        suffix = model_name.split("/", 1)[1]
        if suffix in rates:
            return rates[suffix]
    key = f"{driver}/{model_name}"
    if key in rates:
        return rates[key]
    hits = [k for k in rates if k.endswith("/" + model_name)]
    prefixes = {"codex": ("openai/", "chatgpt/"),
                "claudeAgent": ("anthropic/",),
                "opencode": ("opencode/", "opencode-go/")}.get(driver, ())
    for pref in prefixes:
        for hit in hits:
            if hit.startswith(pref):
                return rates[hit]
    if len(hits) == 1:
        return rates[hits[0]]
    return None

def _model_cost(rate, inp, cached_in, cache_creation, outp):
    if not rate:
        return None
    # Turn inputTokens are GROSS (cached/creation are subsets), so
    # subtract both before charging the input rate — otherwise cache
    # creation is billed twice.
    uncached = max(0, inp - cached_in - cache_creation)
    return (uncached * rate["input"] + cached_in * rate["cacheRead"]
            + cache_creation * rate["cacheWrite"] + outp * rate["output"])

def _usage_add_row(providers, provider, tid, started, model,
                   inp, outp, cached_in, reasoning, cache_creation):
    p = providers.setdefault(provider, {
        "turns": 0, "inputTokens": 0, "outputTokens": 0,
        "cachedInputTokens": 0, "reasoningTokens": 0, "cacheCreationTokens": 0,
        "threads_set": set(), "lastUsedAt": "", "models": {},
        # Chart series buckets (R12): day and hour keys -> [tokens, cost-input-tuple]
        # Cost is resolved at shape time (rates known there); buckets store
        # the raw token tuple so pricing stays in one place.
        "by_day": {}, "by_hour": {}})
    m = p["models"].setdefault(model, {
        "turns": 0, "inputTokens": 0, "outputTokens": 0,
        "cachedInputTokens": 0, "reasoningTokens": 0, "cacheCreationTokens": 0,
        "threads_set": set(), "lastUsedAt": ""})
    for agg in (p, m):
        agg["turns"] += 1
        agg["inputTokens"] += inp
        agg["outputTokens"] += outp
        agg["cachedInputTokens"] += cached_in
        agg["reasoningTokens"] += reasoning
        agg["cacheCreationTokens"] += cache_creation
        if tid:
            agg["threads_set"].add(tid)
        if started and str(started) > agg["lastUsedAt"]:
            agg["lastUsedAt"] = str(started)
    # Series buckets on the provider aggregate only (chart is per-provider),
    # keyed per model (R19 QA usage B1): pricing a provider-wide summed
    # bucket with one model's rate made the Cost chart contradict the
    # per-model cost rows (live: $283 chart vs $3.71 rows). Per-model
    # sub-buckets price exactly at shape time; wire shape unchanged.
    sday = str(started or "")
    if len(sday) >= 10:
        day_key = sday[:10]
        b = p["by_day"].setdefault(day_key, {}).setdefault(model, [0, 0, 0, 0, 0])
        b[0] += inp; b[1] += outp; b[2] += cached_in; b[3] += reasoning; b[4] += cache_creation
        if len(sday) >= 13:
            hour_key = sday[:13]
            h = p["by_hour"].setdefault(hour_key, {}).setdefault(model, [0, 0, 0, 0, 0])
            h[0] += inp; h[1] += outp; h[2] += cached_in; h[3] += reasoning; h[4] += cache_creation

def _build_usage_windows():
    # Per-provider/model token usage from provider_turns payloads, all
    # windows (1/7/30/90/all) in ONE streaming scan: pt has no
    # started_at index, so per-window queries rescanned the whole
    # table (and fetched the joined run payload for every row).
    # turnTokenUsage = tokens consumed during that turn (additive;
    # includes cached input resent each turn). tokenUsage is a
    # cumulative context snapshot and is deliberately NOT summed.
    # The inner JOIN to run_attempts is preserved (provider source);
    # the runs payload is fetched only for rows whose model is
    # missing from the turn payload (~11%), via chunked PK lookups.
    from datetime import timedelta
    now0 = datetime.now(timezone.utc)
    cutoffs = {0: ""}
    for d in (1, 7, 30, 90):
        # Fractional-safe cutoff (R19 QA): DB timestamps carry
        # milliseconds ("...30.480Z"); comparing against a
        # second-precision "...Z" cutoff excluded turns just inside
        # the window ('.' < 'Z' lexicographically). Comparing parsed
        # instants instead fixes admission at every boundary.
        cutoffs[d] = now0 - timedelta(days=d)
    aggs = {d: {} for d in cutoffs}
    fallback = []  # (provider, tid, started, tokens..., run_id)
    _t0u = time.time()
    _tscan = _t0u
    _tfb = _t0u
    _nrows_u = 0
    _bits = load_settings_bits()
    acp_runs = {}
    usage_icons = {d: {} for d in cutoffs}

    def emit(provider, tid, started, model, toks, run_id):
        if not model:
            fallback.append((provider, tid, started, toks, run_id))
            return
        # R19 QA: zero-token rows (corrupt/all-null payloads) were
        # counted as turns under real models and an "Unknown model"
        # bucket. A turn with no input and no output carries no usage
        # signal; skip it instead of polluting turn counts.
        if not (toks[0] or toks[1]):
            return
        sdt = parse_iso(started)
        if sdt is None:
            sdt = now0 if started else None
        for d, cut in cutoffs.items():
            if cut == "" or (sdt is not None and sdt >= cut):
                _usage_add_row(aggs[d], provider, tid, started, model, *toks)
                if provider == "acpRegistry":
                    inst = acp_runs.get(run_id, {})
                    usage_icons[d][inst.get("icon", "acpRegistry")] = inst.get("displayName")
    try:
        con = _ro(3)
        try:
            # Hash join in Python: two sequential scans. SQLite's nested
            # loop did one random run_attempts index lookup per turn and
            # took 18s under disk load vs ~0.3s here (measured 2026-12-16:
            # standalone join 5.6s vs 0.33s; same rows/providers).
            amap = {}
            iid_col = _instance_column(con, "orchestration_v2_projection_run_attempts")
            for aid_u, prov_u, rid_u, iid_u in con.execute(
                    f"SELECT attempt_id, provider, run_id, {iid_col} "
                    "FROM orchestration_v2_projection_run_attempts"):
                if prov_u == "acpRegistry":
                    acp_runs[rid_u] = _bits["providerInstances"].get(iid_u) or {}
                amap[aid_u] = (prov_u, rid_u)
            cur = con.execute(
                "SELECT thread_id, started_at, payload_json, run_attempt_id "
                "FROM orchestration_v2_projection_provider_turns")
            for tid, started, payload, aid in cur:
                pair = amap.get(aid)
                if not pair or not pair[0]:
                    continue
                provider, run_id = pair
                inp = outp = cached_in = reasoning = cache_creation = 0
                model = ""
                try:
                    obj = json.loads(payload) if payload else {}
                except Exception:
                    obj = {}
                if isinstance(obj, dict):
                    tu = obj.get("turnTokenUsage") or {}
                    if isinstance(tu, dict):
                        inp = _as_int(tu.get("inputTokens"))
                        outp = _as_int(tu.get("outputTokens"))
                        cached_in = _as_int(tu.get("cachedInputTokens"))
                        reasoning = _as_int(tu.get("reasoningTokens"))
                        cache_creation = _as_int(tu.get("cacheCreationTokens"))
                        models = tu.get("models") or []
                        if models:
                            model = str(models[0])
                    if not model and obj.get("model"):
                        model = str(obj.get("model"))
                emit(provider, tid, started, model,
                     (inp, outp, cached_in, reasoning, cache_creation), run_id)
                _nrows_u += 1
            _tscan = time.time()
            if fallback:
                run_model = {}
                want = sorted({row[4] for row in fallback if row[4]})
                for i in range(0, len(want), 500):
                    chunk = want[i:i + 500]
                    marks = ",".join("?" * len(chunk))
                    for rid, rpayload in con.execute(
                            "SELECT run_id, payload_json FROM orchestration_v2_projection_runs "
                            f"WHERE run_id IN ({marks})", chunk):
                        try:
                            rp = json.loads(rpayload) if rpayload else {}
                        except Exception:
                            rp = {}
                        if isinstance(rp, dict):
                            ms = rp.get("modelSelection") or {}
                            if isinstance(ms, dict) and ms.get("model"):
                                run_model[rid] = str(ms.get("model"))
                for provider, tid, started, toks, run_id in fallback:
                    # R19 QA: never invent an "Unknown model" bucket —
                    # rows whose model cannot be resolved are dropped
                    # (they previously rendered as a fake priced model).
                    if not (toks[0] or toks[1]):
                        continue
                    model = run_model.get(run_id) or ""
                    if not model:
                        continue
                    emit(provider, tid, started, model, toks, run_id)
            _tfb = time.time()
        finally:
            con.close()
    except Exception as _scan_err:
        # R19 QA (usage B2): a failed/partial scan must NOT be shaped,
        # persisted, and served as fresh truth. Log and re-raise so
        # SWR keeps the previous good windows (stale beats zeros).
        sys.stderr.write("[%s usage-scan-failed] %s\n"
                         % (time.strftime("%H:%M:%S"), type(_scan_err).__name__))
        raise
    _tfb = locals().get("_tfb", time.time())
    # Shared shape context computed once for all five windows
    # (hill-climb): bits/labels/rates were rebuilt per window, and
    # _rate_for's linear fallback scan ran per model per window.
    _label_by_driver = {}
    for _inst in _bits["providerInstances"].values():
        _label_by_driver.setdefault(_inst.get("driver") or "",
                                    _inst.get("displayName") or "")
    _rates = cached("rates", 600, _load_rates)
    _overrides = _bits.get("priceOverrides") or {}
    _rate_memo = {}

    def _rate_m(model_name, driver):
        _k = (model_name, driver)
        if _k not in _rate_memo:
            _rate_memo[_k] = _rate_for(model_name, driver, _rates, _overrides)
        return _rate_memo[_k]

    _shape_ctx = (_label_by_driver, _rates, _overrides, _rate_m)
    out_u = {d: _shape_usage(aggs[d], _shape_ctx) for d in cutoffs}
    # The chart groups by driver. Never brand a mixed ACP aggregate as one agent.
    for days, window in out_u.items():
        keys = usage_icons[days]
        for entry in window["providers"]:
            if keys and entry["provider"] == "acpRegistry":
                entry["icon"] = next(iter(keys)) if len(keys) == 1 else "acpRegistry"
                if len(keys) > 1 or entry["icon"] == "acpRegistry":
                    entry["label"] = "ACP Registry"
                else:
                    entry["label"] = keys[entry["icon"]] or "ACP Registry"
    _tend = time.time()
    if _tend - _t0u > 2:
        sys.stderr.write(
            "[%s slow-usage] rows=%s scan=%.0fms fallback=%.0fms shape=%.0fms total=%.0fms\n"
            % (time.strftime("%H:%M:%S"), _nrows_u, (_tscan - _t0u) * 1000,
               (_tfb - _tscan) * 1000, (_tend - _tfb) * 1000, (_tend - _t0u) * 1000))
    return out_u

# A second T3 profile in this installation must never prime from the first.
_usage_profile = hashlib.sha256(os.fsencode(os.path.normcase(T3_HOME))).hexdigest()[:20]
USAGE_CACHE_FILE = os.path.join(BASE, "companion-cache", f"usage-{_usage_profile}.json")
_usage_disk_checked = [False]
# Disk-primed windows schema version (R19 QA): shape changes bump this
# and stale primed files are rejected whole instead of serving wrong
# numbers (legacy flat buckets) or 500ing on a missing window 0.
USAGE_DISK_SCHEMA = 4


def _usage_disk_load():
    try:
        with open(USAGE_CACHE_FILE, encoding="utf-8") as f:
            wrap = json.load(f)
        if not isinstance(wrap, dict) or wrap.get("schema") != USAGE_DISK_SCHEMA:
            return None, 0
        at = float(wrap.get("at") or 0)
        wins_raw = wrap.get("windows")
        if isinstance(wins_raw, dict):
            wins = {}
            for k, v in wins_raw.items():
                try:
                    wins[int(k)] = v
                except (TypeError, ValueError):
                    pass
            if wins and 0 in wins and at > 0:
                return wins, at
    except Exception:
        pass
    return None, 0


def _usage_disk_save(wins):
    try:
        os.makedirs(os.path.dirname(USAGE_CACHE_FILE), exist_ok=True)
        tmp = USAGE_CACHE_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"schema": USAGE_DISK_SCHEMA, "at": time.time(),
                       "windows": {str(k): v for k, v in wins.items()}},
                      f, separators=(",", ":"))
        os.replace(tmp, USAGE_CACHE_FILE)
    except Exception:
        pass


def _usage_build_and_save():
    wins = _build_usage_windows()
    _usage_disk_save(wins)
    return wins


def _usage_prime_from_disk():
    # Persisted across restarts: a restart no longer forces a fresh
    # 12k-row scan before the first Usage open can answer.
    if _usage_disk_checked[0]:
        return
    _usage_disk_checked[0] = True
    wins, at = _usage_disk_load()
    if not wins:
        return
    # Ignore ancient files outright; recent ones seed the cache with
    # their real age so SWR decides fresh / stale / cold.
    if time.time() - at > 24 * 3600:
        return
    with cache_lock:
        ent = cache.get("usage:windows")
        if not ent or isinstance(ent[1], BaseException) or ent[0] < at:
            cache["usage:windows"] = (at, wins)


def load_usage(days=0, wait_cold=True):
    _usage_prime_from_disk()
    windows = cached_swr("usage:windows", 600, _usage_build_and_save,
                         max_stale=6 * 3600, block_cold=wait_cold)
    # R19 QA: never KeyError on a partial primed file — window 0 is
    # required by _usage_disk_load, but a racing rebuild can still
    # swap in a dict without it; degrade to an honest updating shape.
    if not isinstance(windows, dict) or 0 not in windows:
        return {"providers": [], "totals": {}, "updating": True,
                "note": "Usage is updating - try again in a moment."}
    return windows.get(days) or windows[0]


def _shape_usage(providers, ctx):
    # ctx: (label_by_driver, rates, overrides, rate_memo_fn) built once
    # per usage build. R20 cleanup: the ctx=None standalone branch had
    # no caller in-repo (only _build_usage_windows passes ctx); gone.
    label_by_driver, rates, overrides, _rate_m = ctx
    canonical_labels = {"codex": "Codex", "claudeAgent": "Claude Code", "opencode": "OpenCode",
                        "grok": "Grok", "cursor": "Grok Build", "kiro": "Kiro", "fx": "fx", "antigravity": "Antigravity",
                        "pi": "Pi", "muse": "Muse Code", "hermes": "Hermes"}
    now = datetime.now(timezone.utc)
    out = []
    totals = {"turns": 0, "threads": 0, "inputTokens": 0, "outputTokens": 0,
              "cachedInputTokens": 0, "reasoningTokens": 0, "cacheCreationTokens": 0,
              "totalTokens": 0, "costUsd": 0.0, "unpricedTokens": 0,
              "cacheSavingsUsd": 0.0,
              "costByType": {"input": 0.0, "cacheRead": 0.0, "cacheWrite": 0.0,
                             "output": 0.0, "other": 0.0}}
    def _series(p, provider):
        # R12 chart payload: per-day buckets (+ per-hour for the 24h
        # window T3 shows as "Hourly"), priced per model (R19 QA B1)
        # so Σ bucket cost == the provider's per-model costUsd.
        # Buckets: [key, totalTokens, costUsd|null] sorted by key.
        # Legacy disk-primed buckets are flat token lists (no model
        # key): priced with the first priced model's rate as before.
        dom_rate = None
        for _mn, _mm in p["models"].items():
            dom_rate = _rate_m(_mn, provider)
            if dom_rate:
                break
        def shape(buckets):
            rows = []
            for key in sorted(buckets):
                b = buckets[key]
                if isinstance(b, dict):
                    tot = 0
                    c = None
                    for _mn, _bt in b.items():
                        tot += _bt[0] + _bt[1]
                        _r = _rate_m(_mn, provider)
                        if _r:
                            _c = _model_cost(_r, _bt[0], _bt[2], _bt[4], _bt[1])
                            c = _c if c is None else c + _c
                else:
                    tot = b[0] + b[1]
                    c = _model_cost(dom_rate, b[0], b[2], b[4], b[1]) if dom_rate else None
                rows.append([key, tot, round(c, 4) if c is not None else None])
            return rows
        return shape(p.get("by_day") or {}), shape(p.get("by_hour") or {})
    for provider, p in providers.items():
        models = []
        prov_cost = 0.0
        prov_priced = False
        prov_unpriced_tokens = 0
        prov_savings = 0.0
        # Type-cost split for the "by type" bar (R12): accumulate per
        # component across priced models.
        prov_type = {"input": 0.0, "cacheRead": 0.0, "cacheWrite": 0.0,
                     "output": 0.0, "other": 0.0}
        for model_name, m in p["models"].items():
            rate = _rate_m(model_name, provider)
            m_cost = _model_cost(rate, m["inputTokens"], m["cachedInputTokens"],
                                 m["cacheCreationTokens"], m["outputTokens"])
            m_total = m["inputTokens"] + m["outputTokens"]
            if m_cost is None:
                prov_unpriced_tokens += m_total
            else:
                prov_priced = True
                prov_cost += m_cost
                _unc = max(0, m["inputTokens"] - m["cachedInputTokens"]
                           - m["cacheCreationTokens"])
                prov_type["input"] += _unc * rate["input"]
                prov_type["cacheRead"] += m["cachedInputTokens"] * rate["cacheRead"]
                prov_type["cacheWrite"] += m["cacheCreationTokens"] * rate["cacheWrite"]
                prov_type["output"] += m["outputTokens"] * rate["output"]
                # Reasoning tokens are a subset of output (verified on
                # sampled rows: reasoning <= output always) and
                # _model_cost charges them inside output — adding them
                # to "other" double-counted ~2.4% (R19 QA, costByType
                # no longer sums to the headline). Keep the key for
                # wire compat; it stays 0.
                # Savings vs paying cache reads/writes at the input rate.
                prov_savings += (m["cachedInputTokens"] * (rate["input"] - rate["cacheRead"])
                                 + m["cacheCreationTokens"] * (rate["input"] - rate["cacheWrite"]))
            models.append({
                "model": model_name, "turns": m["turns"],
                "threads": len(m["threads_set"]),
                "inputTokens": m["inputTokens"], "outputTokens": m["outputTokens"],
                "cachedInputTokens": m["cachedInputTokens"],
                "reasoningTokens": m["reasoningTokens"],
                "cacheCreationTokens": m["cacheCreationTokens"],
                "totalTokens": m_total,
                "costUsd": m_cost,
                "unpricedTokens": 0 if m_cost is not None else m_total,
                "lastUsedAt": m["lastUsedAt"],
                "ageLabel": age_label(m["lastUsedAt"], now)})
        models.sort(key=lambda e: -e["totalTokens"])
        series_day, series_hour = _series(p, provider)
        entry = {
            "provider": provider,
            "label": canonical_labels.get(provider) or label_by_driver.get(provider) or provider,
            "icon": provider_icon(provider),
            "turns": p["turns"], "threads": len(p["threads_set"]),
            "inputTokens": p["inputTokens"], "outputTokens": p["outputTokens"],
            "cachedInputTokens": p["cachedInputTokens"],
            "reasoningTokens": p["reasoningTokens"],
            "cacheCreationTokens": p["cacheCreationTokens"],
            "totalTokens": p["inputTokens"] + p["outputTokens"],
            "costUsd": prov_cost if prov_priced else None,
            "unpricedTokens": prov_unpriced_tokens,
            "lastUsedAt": p["lastUsedAt"],
            "ageLabel": age_label(p["lastUsedAt"], now),
            "seriesDay": series_day, "seriesHour": series_hour,
            "models": models}
        out.append(entry)
        for k in ("turns", "threads", "inputTokens", "outputTokens",
                  "cachedInputTokens", "reasoningTokens", "cacheCreationTokens", "totalTokens"):
            totals[k] += entry[k]
        if entry["costUsd"] is not None:
            totals["costUsd"] += entry["costUsd"]
        totals["unpricedTokens"] += entry.get("unpricedTokens") or 0
        totals["cacheSavingsUsd"] += prov_savings
        for _tk in totals["costByType"]:
            totals["costByType"][_tk] += prov_type[_tk]
    out.sort(key=lambda e: -e["totalTokens"])
    return {"providers": out, "totals": totals}

def _limits_from_sources(sources):
    entries = []
    label_seen = {}
    for src in sources or []:
        if not isinstance(src, dict):
            continue
        src_label = str(src.get("label") or src.get("id") or "Limits")
        kind = str(src.get("kind") or "")
        accounts = []
        if isinstance(src.get("quotaAccounts"), list) and src["quotaAccounts"]:
            accounts = src["quotaAccounts"]
        elif isinstance(src.get("accounts"), list) and src["accounts"]:
            accounts = src["accounts"]
        elif isinstance(src.get("windows"), list):
            accounts = [src]
        for acct in accounts:
            if not isinstance(acct, dict):
                continue
            ul = acct.get("usageLimits") if isinstance(acct.get("usageLimits"), dict) else None
            wins_raw = []
            if ul and isinstance(ul.get("windows"), list):
                wins_raw = ul["windows"]
            elif isinstance(acct.get("windows"), list):
                wins_raw = acct["windows"]
            windows = []
            max_pct = None
            for w in wins_raw:
                if not isinstance(w, dict):
                    continue
                try:
                    used = float(w.get("usedPercent"))
                except (TypeError, ValueError, OverflowError):
                    continue
                # R19 QA: reject non-finite / out-of-range percents —
                # NaN poisoned max_pct and crashed Lua's floor().
                if not math.isfinite(used):
                    continue
                used = min(100.0, max(0.0, used))
                reset_label = ""
                dt = parse_iso(w.get("resetsAt"))
                if dt is not None:
                    reset_label = "resets " + dt.strftime("%b %d %H:%M")
                windows.append({
                    "label": str(w.get("label") or w.get("kind") or w.get("id") or "window"),
                    "usedPct": used,
                    "resetLabel": reset_label,
                    "resetsAt": w.get("resetsAt") or ""})
                max_pct = used if max_pct is None else max(max_pct, used)
            acct_label = str(acct.get("label") or "")
            acct_label = re.sub(r"\s*\(.*?\)\s*$", "", acct_label).strip()
            driver = str(acct.get("driver") or "")
            plan = str(acct.get("plan") or "")
            base_label = acct_label or src_label
            if driver and driver not in base_label:
                base_label = base_label + " · " + driver
            if plan and plan not in base_label:
                base_label = base_label + " " + plan
            note = ""
            rc = (ul or {}).get("resetCredits") if ul else acct.get("resetCredits")
            if isinstance(rc, dict) and rc.get("availableCount") is not None:
                note = f"{rc['availableCount']} reset credit(s)"
            label_seen[base_label] = label_seen.get(base_label, 0) + 1
            if label_seen[base_label] > 1:
                base_label = base_label + " #" + str(label_seen[base_label])
            iid = acct.get("providerInstanceId") or src.get("providerInstanceId")
            icon_key = provider_icon(driver or kind)
            if isinstance(iid, str) and iid:
                inst = load_settings_bits()["providerInstances"].get(iid) or {}
                icon_key = inst.get("icon") or icon_key
            if icon_key == "generic" and ("opencode" in base_label.lower()
                                          or "opencode" in str(acct.get("providerInstanceId") or "").lower()):
                icon_key = "opencode"
            entries.append({
                "label": base_label,
                "provider": driver or kind or src_label,
                "icon": icon_key,
                "windows": windows,
                "maxUsedPct": max_pct,
                "note": note})
    return entries

def _load_limits():
    # Provider-account quota windows via the server config stream. Keys and
    # source URLs stay server-side; only sanitized windows leave this process.
    try:
        def _done(values):
            for v in values or []:
                if isinstance(v, dict) and v.get("type") == "usageLimitSourcesUpdated":
                    payload = v.get("payload") or {}
                    # An initial empty update must not end the settle
                    # window before real sources arrive.
                    if isinstance(payload.get("sources"), list) and payload["sources"]:
                        return True
            return False
        chunks = _t3_ws_rpc(
            "subscribeServerConfig",
            {"usageLimitSources": True, "usageLimitsCommand": True, "omitKeybindings": True},
            timeout=12, stream=True, stream_until=_done, max_frames=12, settle_seconds=1.0)
        by_key = {}
        order = []
        for values in chunks or []:
            for v in values or []:
                if isinstance(v, dict) and v.get("type") == "usageLimitSourcesUpdated":
                    payload = v.get("payload") or {}
                    if isinstance(payload.get("sources"), list):
                        for src in payload["sources"]:
                            if not isinstance(src, dict):
                                continue
                            key = str(src.get("id") or src.get("kind") or src.get("label") or len(order))
                            if key not in by_key:
                                order.append(key)
                            by_key[key] = src
        sources = [by_key[k] for k in order]
        entries = _limits_from_sources(sources)
        if entries:
            return {"limits": entries, "note": ""}
        return {"limits": [], "note": "Limits unavailable right now. Open T3 Usage on the PC for details."}
    except Exception as e:
        return {"limits": [], "note": f"Limits unavailable: {str(e)[:160]}"}

def load_limits():
    try:
        data = cached_swr("limits", 60, _load_limits, max_stale=1800)
    except TimeoutError:
        # Busy single-flight: same contract as a failed RPC, not a 500.
        return {"limits": [], "note": "Limits unavailable: timed out. Try again."}
    if not data.get("limits") and data.get("note"):
        # Negative-cache the outage for 15s (backdate the entry so the
        # 60s TTL expires 15s after the failed RPC): tab-switching
        # during an outage must not re-run the 1-12s RPC every time.
        # Recovery becomes visible <=15s late.
        with cache_lock:
            ent = cache.get("limits")
            if ent and not isinstance(ent[1], BaseException):
                cache["limits"] = (time.time() - 45, ent[1])
    return data

def load_projects():
    return cached_swr("projects", 300, _load_projects, max_stale=3600)

def load_settings_bits():
    return cached_swr("settingsbits", 300, _load_settings_bits, max_stale=3600)

STYLE = """
body{background:#fff;color:#000;font-family:serif;margin:12px;font-size:20px;line-height:1.35}
h1{font-size:24px;margin:0 0 10px} h2{font-size:20px;margin:14px 0 6px}
a{color:#000} .row{display:block;border:2px solid #000;padding:12px;margin:0 0 10px;text-decoration:none}
.badge{border:2px solid #000;padding:1px 6px;font-weight:bold}
.small{font-size:15px} pre{white-space:pre-wrap;word-wrap:break-word;font-family:serif;font-size:19px;margin:4px 0 14px}
.role{font-weight:bold;border-top:2px solid #000;padding-top:8px;margin-top:12px}
textarea{width:100%;height:130px;font-size:20px} button,input[type=text]{font-size:20px;padding:12px 16px;margin:6px 4px 6px 0}
.nav{display:block;border:2px solid #000;text-align:center;padding:12px;margin:10px 0;text-decoration:none;font-weight:bold}
.err{border:2px solid #000;padding:10px}
"""

def page(title, body):
    return ("<!DOCTYPE html><html><head><meta charset='utf-8'>"
            f"<title>{html.escape(title)}</title><style>{STYLE}</style></head>"
            f"<body>{body}</body></html>").encode()

def esc(x):
    return html.escape("" if x is None else str(x))

_sync_ver_memo = (None, -1, "")  # Keep the object itself to avoid recycled ids.

def _sync_version(seq, refresh=None):
    global _sync_ver_memo
    # Visible-version piggyback: when a threads payload is cached,
    # return a hash of its client-visible fields instead of the raw
    # global seq. During pure streaming the seq moves constantly and
    # the plugin refetched+decoded the 133KiB payload every poll for
    # zero visible change; with the hash it refetches only when
    # something on screen would actually change. Falls back to the
    # numeric seq when no payload is cached yet.
    # R20 cleanup: memoize on (payload identity, minute bucket) — the
    # elapsed bucket already quantizes to minutes, so the digest is
    # exact within a minute and idle polls stop re-hashing ~380 rows.
    try:
        with cache_lock:
            ent = cache.get("threads")
        if not ent or isinstance(ent[1], BaseException):
            return str(seq) if seq else ""
        payload = ent[1]
        # An idle reader only fetches /threads when this value changes.
        # Hashing an old payload forever hides PC-side changes. Compare
        # projection sequences before consulting the visible-row digest.
        if seq and str(seq) != payload.get("seq"):
            # Busy threads advance the seq on every token. While streaming,
            # refresh in the background and only transfer changed row data.
            # Bound stale reuse in case refresh fails or the stream stops.
            age = time.time() - ent[0]
            if not refresh or age >= 30 or not any(
                    t.get("status") == "running" or t.get("waitingOnTask") for t in payload.get("threads", [])):
                return str(seq)
            if age >= 4:
                _swr_spawn("threads", 4, refresh)
        _mb = int(time.time() // 60)
        last_payload, last_bucket, digest = _sync_ver_memo
        if last_payload is payload and last_bucket == _mb:
            return digest
        now = datetime.now(timezone.utc)
        parts = []
        for t in payload.get("threads") or []:
            ws = t.get("waitingSince") or t.get("workingSince") or ""
            bucket = ""
            if ws:
                _p = parse_iso(ws)
                el = (now - _p).total_seconds() if _p else -1
                if el >= 0:
                    bucket = "<1m" if el < 60 else f"{int(el // 60)}m"
            parts.append("|".join(str(t.get(k) or "") for k in (
                "threadId", "title", "status", "waitingForInput", "waitingKind", "waitingOnTask", "sidebarState",
                "attention", "woke", "unread", "runningChildCount", "projectName",
                "projectInitials", "snoozedUntil", "section", "group",
                # R19 QA: model/provider label changes and settle/pin
                # toggles must move the version — they are rendered
                # (row label, hold/swipe menu direction) and were
                # previously invisible to this hash forever.
                "model", "modelLabel", "providerLabel",
                "settled", "pinned", "snoozed",
                # R19 QA (DeepSeek sidebar 5): autoSettle drives the
                # hold-menu label; a PC-side toggle must move the hash.
                "autoSettle")) + "|" + bucket
                # R19 QA: the row renders the LAST 3 provider icons;
                # hashing the first 3 meant a 4th-provider change
                # never refetched. Hash the displayed tail + count.
                + "|" + ",".join(str(x) for x in (t.get("providerIcons") or [])[-3:])
                + "|" + str(len(t.get("providerIcons") or [])))
        # R19 QA: archived shelf is on screen too — a rename/delete
        # there must move the version, not only main-list changes.
        for t in payload.get("archived") or []:
            parts.append("ARCHIVED|" + "|".join(str(t.get(k) or "") for k in (
                "threadId", "title", "projectName", "model", "modelLabel",
                "providerLabel")) + "|" + ",".join(str(x) for x in (t.get("providerIcons") or [])[-3:]))
        wait_parts = []
        for w in payload.get("waiting") or []:
            wait_parts.append(str(w.get("requestId") or "") + "~"
                              + str(w.get("title") or "")[:40] + "~"
                              + str(w.get("prompt") or "")[:60])
        digest = hashlib.sha1(("\n".join(parts) + "\nW:" + ",".join(wait_parts)).encode()).hexdigest()[:16]
        _sync_ver_memo = (payload, _mb, "h" + digest)
        return "h" + digest
    except Exception:
        return str(seq) if seq else ""

def _option_text(value, limit=256):
    if not isinstance(value, str) or not value.strip() or len(value) > limit:
        return ""
    return value.strip() if all(c.isprintable() for c in value) else ""


def _option_descriptors(model):
    # Whitelist only picker fields. Never forward provider configuration,
    # credentials, executable paths or the raw server config to the reader.
    caps = model.get("capabilities")
    raw = caps.get("optionDescriptors") if isinstance(caps, dict) else None
    result = []
    for d in raw if isinstance(raw, list) else []:
        if not isinstance(d, dict) or d.get("type") not in ("boolean", "select"):
            continue
        key = _option_text(d.get("id"))
        if not key or "=" in key or key.startswith("-") or any(x["id"] == key for x in result):
            continue
        desc = {"id": key, "type": d["type"], "label": _option_text(d.get("label")) or key}
        if note := _option_text(d.get("description"), 512):
            desc["description"] = note
        if d["type"] == "select":
            choices = []
            values = d.get("options")
            for opt in values if isinstance(values, list) else []:
                oid = _option_text(opt.get("id")) if isinstance(opt, dict) else ""
                if not oid or any(x["id"] == oid for x in choices):
                    continue
                item = {"id": oid, "label": _option_text(opt.get("label")) or oid}
                if isinstance(opt.get("isDefault"), bool):
                    item["isDefault"] = opt["isDefault"]
                if note := _option_text(opt.get("description"), 512):
                    item["description"] = note
                choices.append(item)
            if not choices:
                continue
            desc["options"] = choices
        for field in ("currentValue", "defaultValue"):
            value = d.get(field)
            if (d["type"] == "boolean" and isinstance(value, bool)) or (
                    d["type"] == "select" and any(x["id"] == value for x in choices)):
                desc[field] = value
        result.append(desc)
    return result


def _selection_options(raw):
    return [{"id": item["id"], "value": item["value"]}
            for item in (raw if isinstance(raw, list) else [])
            if isinstance(item, dict) and _option_text(item.get("id"))
            and (isinstance(item.get("value"), bool) or _option_text(item.get("value")))]


def _live_model_catalog():
    chunks = _t3_ws_rpc("subscribeServerConfig", {"omitKeybindings": True},
                        timeout=6, stream=True, stream_until=lambda vs: True, max_frames=1)
    providers = chunks[0][0]["config"]["providers"]
    if not isinstance(providers, list):
        raise ValueError("No provider snapshot")
    catalog = {}
    for provider in providers:
        if not isinstance(provider, dict) or not provider.get("enabled"):
            continue
        iid = _option_text(provider.get("instanceId"))
        models = provider.get("models")
        if not iid or not isinstance(models, list):
            continue
        for model in models:
            slug = _option_text(model.get("slug")) if isinstance(model, dict) else ""
            if slug:
                catalog[iid, slug] = {
                    "driver": _option_text(provider.get("driver")) or iid,
                    "label": _option_text(model.get("name")) or _model_pretty_name(slug) or slug,
                    "optionDescriptors": _option_descriptors(model),
                }
    return catalog


def _model_option_args(form, provider, model, build):
    # T3 treats the supplied selection as a replacement. An empty list
    # sends the provider and model with no --option flags (defaults).
    if "options" in form:
        if form.get("optionId") or form.get("optionValue"):
            raise ValueError("Use either options or optionId/optionValue.")
        try:
            options = json.loads(form["options"])
        except (ValueError, RecursionError):
            raise ValueError("Invalid options JSON.") from None
    elif form.get("optionId") or form.get("optionValue"):
        options = [{"id": form.get("optionId"), "value": form.get("optionValue")}]
    else:
        return []
    if not isinstance(options, list) or len(options) > 64:
        raise ValueError("Expected a list of up to 64 options.")
    if not options:
        return []
    if not provider or not model:
        raise ValueError("Options require both a provider and a model.")
    payload = cached("models", 30, build)
    target = next((m for m in payload["models"]
                   if m["provider"] == provider and m["model"] == model), None)
    if target is None:
        raise ValueError("Model unavailable. Refresh the picker and try again.")
    descriptors = {d["id"]: d for d in target.get("optionDescriptors", [])}
    args = []
    for item in options:
        key = item.get("id") if isinstance(item, dict) else None
        if not isinstance(key, str) or key not in descriptors:
            raise ValueError("Unknown or duplicate option for this model. Refresh the picker.")
        d = descriptors.pop(key)
        value = item.get("value")
        if d["type"] == "boolean":
            if isinstance(value, bool):
                value = "true" if value else "false"
            elif value not in ("true", "false"):
                raise ValueError(f"Expected true or false for {key}.")
        elif not any(o["id"] == value for o in d["options"]):
            raise ValueError(f"Invalid choice for {key}.")
        args.extend(["--option", f"{key}={value}"])
    return args


_device_address = None


class H(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        # BaseHTTPRequestHandler may include raw request lines even on parse errors.
        pass

    def log_request(self, code="-", size="-"):
        method = self.command if self.command in ("GET", "POST") else "OTHER"
        sys.stderr.write(f"[kindle-companion] {method} {code}\n")

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; form-action 'self'")
        super().end_headers()

    def _route(self, path):
        parts = [unquote(p) for p in path.split("/") if p]
        if parts[:1] == ["api"]:
            auth = self.headers.get("Authorization", "")
            return [auth[7:] if auth.startswith("Bearer ") else ""] + parts
        # Legacy web UI and local diagnostic tools are loopback-only.
        if self.client_address[0] != "127.0.0.1" or self.connection.getsockname()[0] != "127.0.0.1":
            return []
        return parts

    def send_page(self, title, body, code=200):
        data = page(title, body)
        try:
            self.send_response(code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            # Includes socket timeouts from the per-connection 30s
            # timeout: a vanished client is never a handler error.
            pass

    def do_GET(self):
        self._req_t0 = time.time()
        u = urlparse(self.path)
        parts = self._route(u.path)
        q = parse_qs(u.query)
        if not parts or not _token_ok(parts[0]):
            _auth_failed(self.client_address[0])
            if len(parts) > 1 and parts[1] == "api":
                return self.send_json({"ok": False, "note": "Forbidden (bad token)."}, 403)
            return self.send_page("Kindle Companion", "<h1>Kindle Companion</h1><p>Open the link with your token.</p>", 403)
        rest = parts[1:]
        if len(rest) >= 2 and rest[0] == "t" and not _valid_tid(rest[1]):
            return self.send_page("Bad request", "<h1>Bad thread id</h1>", 400)
        if len(rest) >= 3 and rest[0] == "api" and rest[1] == "t" and not _valid_tid(rest[2]):
            return self.send_json({"ok": False, "note": "Bad thread id."}, 400)
        try:
            if not rest:
                return self.list_page(q)
            if len(rest) == 2 and rest[0] == "t":
                return self.thread_page(rest[1], q)
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "threads":
                return self.api_threads()
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "projects":
                return self.api_projects()
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "favorites":
                return self.api_favorites()
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "models":
                return self.api_models(q)
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "commands":
                return self.api_commands()
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "usage":
                return self.api_usage(q)
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "sync":
                return self.api_sync()
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "search":
                return self.api_search(q)
            if len(rest) == 3 and rest[0] == "api" and rest[1] == "usage" and rest[2] == "limits":
                return self.api_usage_limits()
            if len(rest) == 4 and rest[0] == "api" and rest[1] == "t" and rest[3] == "live":
                # R19 QA (DeepSeek sidebar 3): validate like every
                # sibling route instead of issuing SQL on junk keys.
                if not _valid_tid(rest[2]):
                    return self.send_json({"ok": False, "note": "Bad thread id."}, 400)
                return self.api_thread_live(rest[2])
            if len(rest) == 3 and rest[0] == "api" and rest[1] == "t":
                return self.api_thread(rest[2], q)
            if rest and rest[0] == "api" and len(rest) == 2 and rest[1] == "file":
                return self.api_file(q)
            if rest and rest[0] == "api":
                return self.send_json({"ok": False, "note": "Not found."}, 404)
            return self.send_page("Not found", "<h1>Not found</h1>", 404)
        except Exception as e:
            if rest and rest[0] == "api":
                return self.send_json({"ok": False, "note": "PC companion error. Check the desktop app."}, 500)
            return self.send_page("Error", f"<h1>Error</h1><div class='err'><pre>{esc(str(e)[:300])}</pre></div><a class='nav' href='/{TOKEN}/'>Thread list</a>", 500)

    def api_file(self, q):
        from file_preview import preview, FileAccessError, normalize_request_path
        tid = (q.get("thread") or [""])[0]
        if not _valid_tid(tid):
            return self.send_json({"note": "Access denied."}, 400)
        con = _ro(3)
        try:
            row = con.execute(
                "SELECT p.workspace_root, json_extract(t.payload_json, '$.worktreePath') "
                "FROM orchestration_v2_projection_threads t LEFT JOIN projection_projects p "
                "ON t.project_id=p.project_id AND p.deleted_at IS NULL "
                "WHERE t.thread_id=? AND t.deleted_at IS NULL", (tid,)).fetchone()
            path = q.get("path", [""])[0]
            attachments = os.path.join(T3_HOME, "userdata", "attachments")
            if path.startswith("attachment://"):
                name = path[len("attachment://"):]
                if (not name or name != os.path.basename(name) or ":" in name
                        or "\\" in name):
                    return self.send_json({"note": "Access denied."}, 422)
                path = os.path.join(attachments, name)
            else:
                path = normalize_request_path(path)
            q = dict(q, path=[path])
            if os.path.normcase(os.path.dirname(path)) == os.path.normcase(attachments):
                name = os.path.basename(path)
                if (not row or not name
                        or not _attachment_mentioned(con, tid, name)):
                    return self.send_json({"note": "Access denied."}, 422)
                row = (attachments, None)
        finally:
            con.close()
        if not row:
            return self.send_json({"note": "Access denied."}, 404)
        root = row[1] or row[0]
        if root and os.path.realpath(root) == os.path.realpath(os.path.expanduser("~")):
            root = None
        roots = [root] + os.environ.get("T3_PROJECT_ROOTS", "").split(os.pathsep)
        try:
            result = preview(q, roots, _strip_markdown, attachments=attachments)
        except FileAccessError as exc:
            return self.send_json({"note": str(exc)}, 422)
        except (OSError, ValueError, RuntimeError):
            return self.send_json({"note": "Cannot read this file."}, 422)
        if result.get("kind") == "markdown" and result.get("links"):
            _disambiguate_link_labels(result["links"])
        self.send_json(result)

    def do_POST(self):
        self._req_t0 = time.time()
        u = urlparse(self.path)
        parts = self._route(u.path)
        # Authenticate BEFORE reading the body, and cap it: an unbounded
        # pre-auth read lets any client pin handler threads indefinitely.
        _is_api = len(parts) > 1 and parts[1] == "api"
        if not parts or not _token_ok(parts[0]):
            _auth_failed(self.client_address[0])
            if _is_api:
                return self.send_json({"ok": False, "note": "Forbidden (bad token)."}, 403)
            return self.send_page("Forbidden", "<h1>Forbidden</h1>", 403)
        try:
            self.request.settimeout(30)
            length = int(self.headers.get("Content-Length") or 0)
        except (ValueError, OSError):
            if _is_api:
                return self.send_json({"ok": False, "note": "Bad request."}, 400)
            return self.send_page("Bad request", "<h1>Bad request</h1>", 400)
        if length < 0 or length > 1048576:
            if _is_api:
                return self.send_json({"ok": False, "note": "Request too large (max 1 MiB)."}, 413)
            return self.send_page("Too large", "<h1>Request too large</h1>", 413)
        try:
            body = self.rfile.read(length) if length else b""
            if len(body) != length:
                raise ValueError("Incomplete request body")
            raw = body.decode("utf-8")
            form = {k: v[0] for k, v in parse_qs(raw, errors="strict").items()}
        except Exception:
            if _is_api:
                return self.send_json({"ok": False, "note": "Bad request body."}, 400)
            return self.send_page("Bad request", "<h1>Bad request</h1>", 400)
        try:
            if len(parts) == 3 and parts[0] == TOKEN and parts[1] == "t" and parts[2] == "send":
                tid = form.get("threadId", "")
                text = form.get("text") or ""
                if not tid or not _valid_tid(tid) or not text.strip():
                    note = "Nothing sent: empty text or bad thread."
                else:
                    try:
                        p = run_t3(["thread", "send", tid, "-"], timeout=45, stdin_text=text)
                        note = "Sent." if p.returncode == 0 else f"Send failed: {((p.stderr or p.stdout or '').strip()[:160]) or ('exit ' + str(p.returncode))}"
                    except _T3Busy:
                        # Spawn never started: provably NOT sent.
                        note = "Send not started - server busy. Nothing was sent; tap Send again."
                    except (subprocess.TimeoutExpired, TimeoutError):
                        note = "Send timed out - outcome unknown; it may have been delivered. Check the thread before resending."
                    _invalidate_mutation(tid)
                return self.redirect(f"/{TOKEN}/t/{quote(tid)}", note)
            if len(parts) == 3 and parts[0] == TOKEN and parts[1] == "t" and parts[2] == "stop":
                tid = form.get("threadId", "")
                # R19 QA: validate like every other mutation path —
                # a leading-dash tid reached the CLI fallback as a flag.
                if not tid or not _valid_tid(tid):
                    return self.redirect(f"/{TOKEN}/", "Stop not sent: bad thread.")
                ok_stop_b, note = self.try_stop(tid)
                _invalidate_mutation(tid)
                return self.redirect(f"/{TOKEN}/t/{quote(tid)}", note)
            if len(parts) == 3 and parts[0] == TOKEN and parts[1] == "t" and parts[2] == "approval":
                tid = form.get("threadId", "")
                request_id = (form.get("requestId") or "").strip()[:256]
                decision = (form.get("decision") or "").strip()
                if not tid or not _valid_tid(tid) or not request_id or decision not in ("accept", "acceptAlways", "decline"):
                    note = "Approval not sent: missing request or decision."
                else:
                    ok_b, note = dispatch_command(
                        {"type": "runtime-request.respond", "threadId": tid,
                         "requestId": request_id, "decision": decision})
                    note = note if ok_b else f"Approval failed: {note}"
                    _invalidate_mutation(tid)
                return self.redirect(f"/{TOKEN}/t/{quote(tid)}", note)
            if len(parts) == 3 and parts[1] == "api" and parts[2] == "threads":
                project_id = (form.get("projectId") or "").strip()[:256]
                text = form.get("text") or ""
                if not project_id or not text.strip():
                    return self.send_json({"ok": False, "note": "projectId and text are required."})
                cargs = ["thread", "start", project_id, "-", "--json"]
                title = (form.get("title") or "").strip()[:256]
                if title:
                    cargs += ["--title", title]
                else:
                    # Without this opt-in the CLI keeps the prompt's first line.
                    cargs.append("--generate-title")
                prov = (form.get("provider") or "").strip()[:256]
                model = (form.get("model") or "").strip()[:256]
                if prov and model:
                    cargs += ["--provider", prov, "--model", model]
                try:
                    cargs += _model_option_args(form, prov, model, self._build_models_payload)
                except ValueError as err:
                    return self.send_json({"ok": False, "note": str(err)})
                try:
                    p = run_t3(cargs, timeout=45, stdin_text=text)
                except _T3Busy:
                    return self.send_json({"ok": False, "note": "Create not started - server busy. Nothing was created; tap Create again."})
                except (subprocess.TimeoutExpired, TimeoutError):
                    return self.send_json({"ok": False, "note": "Create timed out - outcome unknown, the thread may have been created. Check the list before retrying."})
                new_id = ""
                try:
                    new_id = json.loads(p.stdout or "{}").get("threadId") or ""
                except Exception:
                    pass
                cache_invalidate_sidebar()
                cache_invalidate("models")
                # R19 QA (DeepSeek sidebar 4): the catalog is built
                # from cached_swr("list:models", ...) — drop it too
                # or a new thread's model stays out of the picker
                # for up to 10 minutes.
                cache_invalidate("list:models")
                if p.returncode == 0 and new_id:
                    return self.send_json({"ok": True, "threadId": new_id, "note": "Thread created."})
                if p.returncode == 0:
                    # R19 QA: rc==0 but unparseable stdout — the thread
                    # was very likely created; say so honestly instead
                    # of reporting a definite failure.
                    return self.send_json({"ok": False, "note": "Create reported success but returned no thread id - the thread was probably created. Check the list."})
                return self.send_json({"ok": False, "note": f"Create failed: {((p.stderr or p.stdout or '').strip()[:200]) or ('exit ' + str(p.returncode))}"})
            if len(parts) == 5 and parts[1] == "api" and parts[2] == "t" and parts[4] in ("send", "stop", "configure", "action", "approval", "answer"):
                tid = parts[3]
                if not _valid_tid(tid):
                    return self.send_json({"ok": False, "note": "Bad thread id."})
                if parts[4] == "send":
                    text = form.get("text") or ""
                    if not text.strip():
                        return self.send_json({"ok": False, "note": "Empty text."})
                    try:
                        p = run_t3(["thread", "send", tid, "-"], timeout=45, stdin_text=text)
                    except _T3Busy:
                        # Spawn never started: provably NOT sent.
                        return self.send_json({"ok": False, "note": "Send not started - server busy. Nothing was sent; tap Send again."})
                    except (subprocess.TimeoutExpired, TimeoutError):
                        # The message may already have been delivered
                        # server-side; say so instead of a plain failure
                        # that invites a duplicate resend.
                        return self.send_json({"ok": False, "note": "Send timed out - outcome unknown, it may have been delivered. Check the thread before resending."})
                    note = "Sent." if p.returncode == 0 else f"Send failed: {((p.stderr or p.stdout or '').strip()[:200]) or ('exit ' + str(p.returncode))}"
                    _invalidate_mutation(tid)
                    return self.send_json({"ok": p.returncode == 0, "note": note,
                                           "promptDigest": _prompt_digest(text)})
                if parts[4] == "configure":
                    prov = (form.get("provider") or "").strip()[:256]
                    model = (form.get("model") or "").strip()[:256]
                    if not prov or not model:
                        return self.send_json({"ok": False, "note": "provider and model are required."})
                    cargs_cfg = ["thread", "configure", tid, "--provider", prov,
                                 "--model", model, "--json"]
                    try:
                        cargs_cfg += _model_option_args(form, prov, model, self._build_models_payload)
                    except ValueError as err:
                        return self.send_json({"ok": False, "note": str(err)})
                    try:
                        p = run_t3(cargs_cfg, timeout=45)
                    except _T3Busy:
                        return self.send_json({"ok": False, "note": "Configure not started - server busy. Nothing was changed; tap again."})
                    except (subprocess.TimeoutExpired, TimeoutError):
                        return self.send_json({"ok": False, "note": "Configure timed out - outcome unknown, the settings may have applied. Reopen the thread to check."})
                    parsed = {}
                    try:
                        parsed = json.loads(p.stdout or "{}")
                    except Exception:
                        pass
                    _invalidate_mutation(tid)
                    if p.returncode != 0:
                        note = f"Configure failed: {((p.stderr or p.stdout or '').strip()[:200]) or ('exit ' + str(p.returncode))}"
                        return self.send_json({"ok": False, "note": note})
                    cfg_note = (f"Model set to {parsed.get('model') or model} "
                                f"({parsed.get('instanceId') or prov}). Applies next turn.")
                    popts = _selection_options(parsed.get("options"))
                    opt_parts = [f"{o.get('id')}={o.get('value')}" for o in popts
                                 if isinstance(o, dict) and o.get("id")]
                    if opt_parts:
                        cfg_note += " Options: " + ", ".join(opt_parts) + "."
                    return self.send_json({
                        "ok": True,
                        "note": cfg_note,
                        "options": popts,
                        "provider": parsed.get("instanceId") or prov,
                        "model": parsed.get("model") or model})
                if parts[4] == "action":
                    action = (form.get("action") or "").strip()
                    extra = {k: (form.get(k) or "") for k in
                             ("title", "mode", "runId", "targetRunId",
                              "beforeRunId", "enabled", "text", "group", "expectedGroup")}
                    ok_action, note = self.thread_action(
                        tid, action, (form.get("snoozeUntil") or "").strip(), extra)
                    if action in ("visit", "mark_unread"):
                        cache_invalidate_sidebar()
                    else:
                        _invalidate_mutation(tid)
                    return self.send_json({"ok": ok_action, "note": note})
                if parts[4] == "approval":
                    request_id = (form.get("requestId") or "").strip()[:256]
                    decision = (form.get("decision") or "").strip()
                    if not request_id:
                        return self.send_json({"ok": False, "note": "requestId is required."})
                    if decision not in ("accept", "acceptForSession", "acceptAlways", "decline", "cancel"):
                        return self.send_json({"ok": False, "note": f"Unknown decision: {decision or '(empty)'}"})
                    cmd = {"type": "runtime-request.respond", "threadId": tid,
                           "requestId": request_id, "decision": decision}
                    feedback = (form.get("feedback") or "").strip()
                    if feedback:
                        cmd["feedback"] = feedback[:500]
                    ok_appr, note = dispatch_command(cmd)
                    _invalidate_mutation(tid)
                    return self.send_json({"ok": ok_appr, "note": note})
                if parts[4] == "answer":
                    request_id = (form.get("requestId") or "").strip()[:256]
                    if not request_id:
                        return self.send_json({"ok": False, "note": "requestId is required."})
                    if (form.get("dismiss") or "").strip() == "1":
                        ok_ans, note = dispatch_command(
                            {"type": "thread.user-input.dismiss", "threadId": tid,
                             "requestId": request_id})
                        _invalidate_mutation(tid)
                        return self.send_json({"ok": ok_ans, "note": note})
                    raw_answers = (form.get("answersJson") or "").strip()
                    if len(raw_answers) > 65536:
                        return self.send_json({"ok": False, "note": "answersJson too large."})
                    try:
                        answers = json.loads(raw_answers) if raw_answers else {}
                    except Exception:
                        return self.send_json({"ok": False, "note": "answersJson is not valid JSON."})
                    if not isinstance(answers, dict) or not answers:
                        return self.send_json({"ok": False, "note": "answers are required."})
                    clean = {}
                    for qid, val in answers.items():
                        if isinstance(val, list):
                            clean[str(qid)] = [str(v)[:4096] for v in val[:50]]
                        elif isinstance(val, str):
                            clean[str(qid)] = val[:4096]
                        else:
                            clean[str(qid)] = str(val)[:4096]
                    ok_ans, note = dispatch_command(
                        {"type": "runtime-request.respond", "threadId": tid,
                         "requestId": request_id, "answers": clean})
                    _invalidate_mutation(tid)
                    return self.send_json({"ok": ok_ans, "note": note})
                ok_stop, stop_note = self.try_stop(tid)
                _invalidate_mutation(tid)
                return self.send_json({"ok": ok_stop, "note": stop_note})
            if len(parts) > 1 and parts[1] == "api":
                return self.send_json({"ok": False, "note": "Not found."}, 404)
            return self.send_page("Not found", "<h1>Not found</h1>", 404)
        except Exception as e:
            if len(parts) > 1 and parts[1] == "api":
                return self.send_json({"ok": False, "note": "PC companion error. Check the desktop app."}, 500)
            return self.send_page("Error", f"<h1>Error</h1><div class='err'><pre>{esc(str(e)[:300])}</pre></div>", 500)

    def redirect(self, path, note):
        try:
            self.send_response(303)
            self.send_header("Location", f"{path}?note=Check%20thread%20for%20result")
            self.end_headers()
        except OSError:
            pass

    def thread_action(self, tid, action, snooze_until="", extra=None):
        # Thread/queue actions via T3 orchestration.dispatchCommand over WS.
        # Payload shapes verified against the T3 bundle schemas.
        extra = extra or {}
        commands = {
            "pin": ("thread.pin", {"threadId": tid}),
            "unpin": ("thread.unpin", {"threadId": tid}),
            "settle": ("thread.settle", {"threadId": tid}),
            "unsettle": ("thread.unsettle", {"threadId": tid, "reason": "user"}),
            "wake": ("thread.unsnooze", {"threadId": tid, "reason": "user"}),
            "unsnooze": ("thread.unsnooze", {"threadId": tid, "reason": "user"}),
            "archive": ("thread.archive", {"threadId": tid}),
            "unarchive": ("thread.unarchive", {"threadId": tid}),
            "resume_queue": ("queue.resume", {"threadId": tid}),
            "mark_unread": ("thread.mark-unread", {"threadId": tid}),
            "regen_title": ("thread.metadata.update", {"threadId": tid, "regenerateTitle": True}),
            "visit": ("thread.visit", {"threadId": tid,
                        "visitedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")}),
        }
        if action == "force_stop":
            try:
                run_id = _latest_active_run(tid, strict=True)
            except Exception:
                return False, "Force stop not sent: could not confirm active run."
            if not run_id:
                return True, "No active run to stop."
            try:
                value = _t3_ws_rpc("orchestration.forceStopThread",
                                   {"threadId": tid, "runId": run_id}, timeout=30)
            except Exception as e:
                return False, f"Force stop failed: {str(e)[:300]}"
            outcome = value.get("outcome") if isinstance(value, dict) else None
            shared = value.get("sharedWithThreadIds") if isinstance(value, dict) else None
            if outcome not in ("killed", "released", "releasing", "shared"):
                return False, "Force stop outcome unknown. Check the thread before retrying."
            note = f"Force stop: {outcome}."
            if shared:
                note += f" Process also served {len(shared)} other thread(s)."
            return True, note
        if action == "snooze":
            if not snooze_until:
                return False, "snoozeUntil is required."
            if parse_iso(snooze_until) is None:
                return False, f"Bad snoozeUntil: {snooze_until[:60]}"
            commands["snooze"] = ("thread.snooze",
                                  {"threadId": tid, "snoozedUntil": snooze_until})
        elif action == "group":
            try:
                target = json.loads(extra.get("group", ""))
                expected = json.loads(extra.get("expectedGroup", ""))
            except (ValueError, TypeError):
                return False, "Invalid group data."
            if isinstance(target, dict) and "id" not in target:
                target["id"] = str(uuid.uuid4())
            if any(g is not None and not _thread_group(g) for g in (target, expected)):
                return False, "Invalid group ID or name (1 to 80 characters)."
            commands[action] = ("thread.group.set", {"threadId": tid,
                                "group": _thread_group(target), "expectedGroup": _thread_group(expected)})
        elif action == "rename":
            title = (extra.get("title") or "").strip()[:256]
            if not title:
                return False, "title is required."
            commands["rename"] = ("thread.metadata.update", {"threadId": tid, "title": title})
        elif action == "set_interaction_mode":
            mode = (extra.get("mode") or "").strip()
            if mode not in ("default", "plan"):
                return False, f"Bad interaction mode: {mode[:60]}"
            commands[action] = ("thread.interaction-mode.set",
                                {"threadId": tid, "interactionMode": mode})
        elif action == "set_runtime_mode":
            mode = (extra.get("mode") or "").strip()
            if mode not in ("approval-required", "auto-accept-edits", "auto", "full-access"):
                return False, f"Bad runtime mode: {mode[:60]}"
            commands[action] = ("thread.runtime-mode.set",
                                {"threadId": tid, "runtimeMode": mode})
        elif action == "auto_settle":
            val = (extra.get("enabled") or "").strip().lower()
            if val not in ("true", "false"):
                return False, "enabled must be true or false."
            commands[action] = ("thread.auto-settle.set",
                                {"threadId": tid, "enabled": val == "true"})
        elif action == "fork":
            fork_target = str(uuid.uuid4())
            commands[action] = ("thread.fork",
                                {"createdBy": "user", "creationSource": "web",
                                 "sourceThreadId": tid,
                                 "targetThreadId": fork_target,
                                 "sourcePoint": {"type": "latest_stable"}})
        elif action in ("queue_cancel", "queue_start", "queue_edit",
                        "queue_promote", "queue_reorder"):
            run_id = (extra.get("runId") or "").strip()[:256]
            if not run_id:
                return False, "runId is required."
            if action == "queue_cancel":
                commands[action] = ("queued-run.cancel", {"threadId": tid, "runId": run_id})
            elif action == "queue_start":
                commands[action] = ("queued-run.start", {"threadId": tid, "runId": run_id})
            elif action == "queue_edit":
                text = extra.get("text") or ""
                if not text.strip():
                    return False, "text is required."
                commands[action] = ("queued-run.edit",
                                    {"threadId": tid, "runId": run_id, "text": text})
            elif action == "queue_promote":
                target = (extra.get("targetRunId") or "").strip()[:256]
                if not target:
                    return False, "targetRunId is required."
                commands[action] = ("queued-message.promote-to-steer",
                                    {"threadId": tid, "queuedRunId": run_id,
                                     "targetRunId": target})
            else:
                before = (extra.get("beforeRunId") or "").strip()[:256] or None
                commands[action] = ("queued-run.reorder",
                                    {"threadId": tid, "runId": run_id,
                                     "beforeRunId": before})
        if action not in commands:
            return False, f"Unknown action: {action or '(empty)'}"
        ctype, payload = commands[action]
        ok_d, note_d = dispatch_command({"type": ctype, **(payload or {})})
        if action == "fork" and ok_d:
            # Note carries the minted id after "|" so the plugin can
            # open the fork instead of dropping the user on the list.
            return True, "Fork created|" + fork_target
        return ok_d, note_d

    def try_stop(self, tid):
        # Returns (ok, note). DB-first: the projection runs table knows
        # every active status (queued/preparing/starting/running/
        # waiting), so a flaky CLI show can no longer make Stop fail
        # when the run id was right there. CLI is only the fallback.
        run_id = ""
        db_failed = False
        try:
            con = _ro(3)
            try:
                # Prefer the actually-running run over a newer queued
                # follow-up (ordinal DESC alone would pick the queued
                # one and leave the turn running); queued is fallback.
                row = con.execute(
                    "SELECT run_id FROM orchestration_v2_projection_runs "
                    "WHERE thread_id=? AND status IN "
                    "('queued','preparing','starting','running','waiting') "
                    "ORDER BY CASE WHEN status='queued' THEN 1 ELSE 0 END, "
                    "ordinal DESC LIMIT 1", (tid,)).fetchone()
                run_id = row[0] if row else ""
            finally:
                con.close()
        except Exception:
            db_failed = True
            run_id = ""
        cli_checked = False
        if not run_id and db_failed:
            # Only pay the CLI spawn when the DB could not answer.
            try:
                show = run_json(["thread", "show", tid, "--json"], timeout=30)
                cli_checked = True
                th = (show.get("thread") or show) if isinstance(show, dict) else {}
                run_id = th.get("activeRunId") or ""
            except Exception:
                run_id = ""
        if not run_id and db_failed and not cli_checked:
            # Neither source could confirm state: honest unknown,
            # not a false "nothing to stop" success.
            return False, "Stop outcome unknown: could not confirm run state."
        if not run_id:
            # Nothing running is the desired end state, not a failure:
            # report success so the plugin shows it as a plain note.
            return True, "No active run to stop."
        ok, note = dispatch_command({"type": "run.interrupt", "threadId": tid,
                                     "runId": run_id, "holdQueue": True})
        return ok, (note if ok else f"Stop failed: {note}")

    def send_json(self, obj, code=200):
        # Compact separators: the Kindle parses every byte on a weak
        # CPU; default separators add ~24KiB to the threads payload.
        # Identity memo (hill-climb): cached payloads (threads/usage)
        # are the same dict object across polls and must not be
        # re-dumped per request. Strong ref held -> id can't recycle;
        # ring capped at 4 entries, oldest dropped.
        _ent = _json_bytes_cache.get(id(obj))
        if _ent is not None and _ent[0] is obj:
            data = _ent[1]
        else:
            data = json.dumps(obj, separators=(",", ":")).encode()
            if len(_json_bytes_cache) >= 4:
                _json_bytes_cache.clear()
            _json_bytes_cache[id(obj)] = (obj, data)
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            # Includes socket timeouts from the per-connection 30s
            # timeout: a vanished client is never a handler error.
            pass

    def api_threads(self):
        # One stable payload cache (4s, single-flight): a per-seq key
        # defeated both TTL reuse and dedup during streaming, because
        # the global seq advances on nearly every poll. A payload up
        # to 4s stale self-heals on the next poll cycle (the plugin's
        # baseline-seq check just refetches once more).
        # Seq guard: when nothing changed since the last build, serve
        # that payload even past the 4s TTL (up to 30s). This kills
        # the stacked-timeout rebuild spikes under DB write load;
        # during streaming the seq always moves, so the 4s path runs.
        # R19 QA: tag stale SWR serves with updating=True so the
        # plugin never presents 15-minute-old data as freshly synced.
        now_seq = _sync_seq()
        with cache_lock:
            ent = cache.get("threads")
            if (ent and not isinstance(ent[1], BaseException)
                    and now_seq and ent[1].get("seq") == str(now_seq)
                    and time.time() - ent[0] < 30):
                cache["threads"] = cache.pop("threads")
                # R19 QA: this seq-guard serve can be up to 30s old;
                # tag it like the SWR path below (copy, never mutate
                # the cached dict — send_json memoizes by identity).
                _p = ent[1]
                if "updating" not in _p:
                    _p = dict(_p)
                    _p["updating"] = True
            else:
                _p = None
        # Never hold the global cache lock across a slow client write.
        if _p is not None:
            return self.send_json(_p)
        payload = cached_swr("threads", 4, self._build_threads_payload, max_stale=900)
        if isinstance(payload, dict) and payload.get("seq") != str(now_seq):
            # Serving a payload built before the current seq: it is
            # stale by construction (background refresh in flight).
            if "updating" not in payload:
                payload = dict(payload)
                payload["updating"] = True
        return self.send_json(payload)

    def _build_threads_payload(self):
        # Build-start seq embedded in the payload: the plugin must not
        # mark a baseline newer than this payload as synced, or lost
        # updates freeze (payload can be seconds behind the newest seq).
        build_seq = _sync_seq()
        # The outer payload is already single-flight. Don't stamp a newer
        # sequence onto stale inner rows or the update will never be seen.
        threads = cached("list", 0, _thread_list_source)
        projects = load_projects()
        insts = load_settings_bits()["providerInstances"]
        now = datetime.now(timezone.utc)
        providers_map = load_thread_providers()
        out = []
        for t in threads:
            _tid = t.get("threadId") or t.get("id") or ""
            if not _tid:
                continue
            if t.get("parentThreadId"):
                # Subagent/delegated threads nest under their parent in T3;
                # keep them out of the flat shelves (parent shows a count).
                continue
            pid = t.get("projectId") or ""
            proj = projects.get(pid, {})
            inst_id = t.get("providerInstanceId") or ""
            inst = insts.get(inst_id, {})
            icon_keys = list(providers_map.get(_tid) or [])
            cur_key = inst.get("icon") or provider_icon(inst_id)
            if inst_id:
                if cur_key in icon_keys:
                    icon_keys.remove(cur_key)
                icon_keys.append(cur_key)
            outcome = _sidebar_outcome(t)
            attention = outcome if outcome in ("failed", "interrupted") else ""
            _section = derive_section(t, now)
            _su = parse_iso(t.get("snoozedUntil"))
            _lv = parse_iso(t.get("lastVisitedAt"))
            _completed = parse_iso(t.get("completedAt"))
            woke_flag = bool(_su and _su <= now
                             and (now - _su).days < 7
                             and (_lv is None or _lv < _su)
                             and (_completed is None or _completed < _su)
                             and not t.get("settled") and not t.get("waitingForInput")
                             and (t.get("status") or "") not in ("running", "queued"))
            unread_flag = outcome == "completed"
            # Slim wire record: fields the plugin never reads from the
            # sidebar list were dropped (runtime/interaction modes,
            # ungrouped projectId/icon fields, updatedAt, parentThreadId,
            # childCount, itemCount, activity/activityKind,
            # pendingBackgroundTasks) — ~110KiB across the list.
            out.append({"threadId": _tid,
                        "group": _thread_group(t.get("group")),
                        "projectId": pid if t.get("group") else "",
                        "attention": attention,
                        **({"sidebarState": t["sidebarState"]} if t.get("sidebarState") else {}),
                        "workingSince": t.get("workingSince") or "",
                        "waitingOnTask": bool(t.get("waitingOnTask")),
                        "waitingSince": t.get("waitingSince") or "",
                        "title": t.get("title") or "", "status": t.get("status") or "",
                        "model": t.get("model") or "",
                        "waitingForInput": bool(t.get("waitingForInput")),
                        "providerInstanceId": inst_id,
                        "providerIcons": icon_keys,
                        "providerLabel": inst.get("displayName") or inst_id or (t.get("model") or "").split("/")[0],
                    "modelLabel": _model_pretty_name(t.get("model") or ""),
                        "projectName": proj.get("name") or ("No project" if not pid else ""),
                        "projectInitials": proj.get("initials") or "",
                        "ageLabel": age_label(t.get("updatedAt"), now),
                        "section": _section,
                        "settled": bool(t.get("settled")),
                        # R19 QA: emit snoozed from the derived section,
                        # not the raw until-string: an expired-but-not-
                        # cleared snooze previously offered "Wake now"
                        # on an effectively-awake thread.
                        "snoozed": _section == "snoozed",
                        "snoozedUntil": t.get("snoozedUntil") or "",
                        "pinned": bool(t.get("pinned")),
                        "runningChildCount": _as_int(t.get("runningChildCount")),
                        "waitingKind": t.get("waitingKind") or "",
                        "autoSettle": t.get("autoSettle"),
                        "woke": woke_flag, "unread": unread_flag})
        # Archived shelf data (DB-sourced; the CLI list omits archived
        # threads). Subagent threads excluded via lineage, like the main list.
        def _build_archived():
            rows_out = []
            con = _ro(3)
            try:
                arows = con.execute(
                    "SELECT thread_id, title, project_id, provider_instance_id, updated_at, payload_json "
                    "FROM orchestration_v2_projection_threads "
                    "WHERE archived_at IS NOT NULL AND deleted_at IS NULL "
                    "AND json_extract(payload_json, '$.lineage.parentThreadId') IS NULL "
                    "ORDER BY updated_at DESC LIMIT 150").fetchall()
            finally:
                con.close()
            for atid, atitle, apid, aprv, aupd, apayload in arows:
                ap = _loads_dict(apayload)
                ams = ap.get("modelSelection") if isinstance(ap.get("modelSelection"), dict) else {}
                ainst = insts.get(aprv or "", {})
                aicons = list(providers_map.get(atid) or [])
                akey = ainst.get("icon") or provider_icon(aprv)
                if aprv:
                    if akey in aicons:
                        aicons.remove(akey)
                    aicons.append(akey)
                aproj = projects.get(apid or "", {})
                rows_out.append({
                    "threadId": atid, "title": atitle or "",
                    "status": "archived", "model": ams.get("model") or "",
                    "waitingForInput": False, "attention": "",
                    "providerInstanceId": aprv or "",
                    "providerIcons": aicons,
                    "providerLabel": ainst.get("displayName") or aprv or "",
                    "projectName": aproj.get("name") or ("No project" if not apid else ""),
                    "projectInitials": aproj.get("initials") or "",
                    "ageLabel": age_label(aupd, now),
                    "section": "archived", "settled": False, "snoozed": False,
                    "snoozedUntil": "", "pinned": bool(ap.get("pinnedAt")),
                    "archived": True})
            return rows_out
        try:
            archived_out = cached("archived", 0, _build_archived)
        except Exception as _arch_err:
            # R19 QA: never silently empty the archived shelf on a
            # DB failure. Serve the last-good cached shelf when one
            # exists; otherwise fail the payload build (SWR keeps the
            # previous threads payload) instead of lying "no archived".
            with cache_lock:
                _aent = cache.get("archived")
            if _aent and not isinstance(_aent[1], BaseException):
                archived_out = _aent[1]
            else:
                raise RuntimeError(f"archived shelf unavailable: {str(_arch_err)[:160]}") from _arch_err
        # Omit default-valued keys (false/0/""/None): every plugin read
        # is falsy-based, and dropping ~15 keys x 359 rows saves
        # another ~60KiB of wire + decode time.
        _keep = ("threadId", "providerIcons", "section", "status")
        for recs in (out, archived_out):
            for rec in recs:
                for kk in [k for k, v in rec.items()
                           if k not in _keep and v in (False, 0, "", None)
                           and not (k == "autoSettle" and v is False)]:
                    del rec[kk]
        return {"threads": out,
                "waiting": cached("waiting", 0, _waiting_requests),
                "archived": archived_out,
                "seq": str(build_seq) if build_seq else ""}

    def api_projects(self):
        projects = sorted(load_projects().values(), key=lambda p: (p.get("name") or "").lower())
        return self.send_json({"projects": projects})

    def api_favorites(self):
        bits = load_settings_bits()
        return self.send_json({
            "favorites": bits["favorites"],
            "providerInstances": sorted(bits["providerInstances"].values(), key=lambda i: i.get("id") or ""),
            "preferences": bits["preferences"]})

    def api_commands(self):
        """Return the same safe command/skill catalog T3 exposes locally.

        Cache files are read-only and only name/description/prefix are sent.
        Absolute skill paths, auth and provider setup are deliberately omitted.
        """
        items = []
        cache_dir = os.path.join(T3_HOME, "caches")
        try:
            for name in sorted(os.listdir(cache_dir)):
                if not name.endswith(".json"):
                    continue
                provider = name[:-5]
                try:
                    with open(os.path.join(cache_dir, name), encoding="utf-8") as f:
                        data = json.load(f)
                except (OSError, ValueError, TypeError):
                    continue
                for entry in (data.get("slashCommands") or []):
                    if isinstance(entry, dict) and isinstance(entry.get("name"), str):
                        items.append({"name": entry["name"][:96], "prefix": "/",
                                      "description": str(entry.get("description") or "")[:240],
                                      "provider": provider})
                for entry in (data.get("skills") or []):
                    if isinstance(entry, dict) and isinstance(entry.get("name"), str) and entry.get("enabled", True):
                        items.append({"name": entry["name"][:96], "prefix": "/",
                                      "description": str(entry.get("description") or "")[:240],
                                      "provider": provider})
        except OSError:
            pass
        # Stable de-duplication keeps the Kindle list compact when providers share skills.
        seen, out = set(), []
        for item in items:
            key = (item["prefix"], item["name"])
            if key not in seen:
                seen.add(key); out.append(item)
        return self.send_json({"ok": True, "items": out, "source": "t3-cache"})

    def api_models(self, q=None):
        if (q or {}).get("fresh") == ["1"]:
            # Manual refresh must not turn a connection failure into a
            # successful response containing old favorites and history.
            try:
                bits = _load_settings_bits()
                payload = self._build_models_payload(fresh_bits=bits)
            except Exception:
                return self.send_json({
                    "ok": False,
                    "note": "Live models unavailable. Check T3 Code and the companion connection."
                }, 503)
            # Publish both together. In-flight old builds cannot overwrite
            # the result used by the next picker open or option validation.
            with cache_lock:
                for key, value in (("settingsbits", bits), ("models", payload)):
                    cache_invalidate(key)
                    cache[key] = (time.time(), value)
            return self.send_json(payload)
        return self.send_json(cached("models", 30, self._build_models_payload))

    def _build_models_payload(self, fresh_bits=None):
        # A successful snapshot is authoritative, including an empty catalog.
        # Fall back to settings and history only when the stream is unavailable.
        try:
            catalog = _live_model_catalog()
        except Exception:
            if fresh_bits is not None:
                raise
            catalog = None
        bits = fresh_bits if fresh_bits is not None else load_settings_bits()
        favset = {(f["provider"], f["model"]) for f in bits["favorites"]}
        insts = bits["providerInstances"]
        models = {}
        order = []

        def add(provider, model, fav):
            if not provider or not model:
                return
            inst = insts.get(provider) or {}
            if inst.get("enabled") is False or (catalog is not None and (provider, model) not in catalog):
                return
            pref = bits["preferences"].get(provider) or {}
            if model in (pref.get("hiddenModels") or []):
                return
            key = (provider, model)
            if key in models:
                models[key]["favorite"] = models[key]["favorite"] or bool(fav)
                return
            metadata = catalog[key] if catalog is not None else {
                "driver": inst.get("driver") or provider,
                "label": _model_pretty_name(model) or model, "optionDescriptors": []}
            effort = next((d for d in metadata["optionDescriptors"]
                           if d["type"] == "select" and d["id"] in
                           ("reasoningEffort", "effort", "variant")), {})
            models[key] = {"provider": provider, "model": model, "favorite": bool(fav),
                           **metadata, "icon": inst.get("icon") or provider_icon(metadata["driver"]),
                           "effortOption": effort.get("id", ""),
                           "efforts": [v["id"] for v in effort.get("options", [])]}
            order.append(key)

        for f in bits["favorites"]:
            add(f["provider"], f["model"], True)
        for iid, pref in bits["preferences"].items():
            for m in pref["favoriteModels"]:
                add(iid, m, True)
        # Full per-instance catalog in the user's configured order, minus
        # hidden/disabled models (newly added models appear without being
        # used on the PC first).
        for iid, pref in bits["preferences"].items():
            for m in pref.get("modelOrder") or []:
                add(iid, m, (iid, m) in favset)
        if catalog is not None:
            for prov, model in catalog:
                add(prov, model, (prov, model) in favset)
        else:
            threads = cached_swr("list:models", 600, _thread_list_source, max_stale=86400)
            for t in threads:
                prov = t.get("providerInstanceId") or ""
                model = t.get("model") or ""
                add(prov, model, (prov, model) in favset)
        out = [models[k] for k in order]
        out.sort(key=lambda e: 0 if e["favorite"] else 1)
        # Disambiguate shared display names by model route or provider.
        _names = {}
        for e in out:
            _names[e["label"]] = _names.get(e["label"], 0) + 1
        for e in out:
            if _names.get(e["label"], 0) > 1:
                s = e.get("model") or ""
                p = e.get("provider") or ""
                if p and s.startswith(p + "/"):
                    s = s[len(p) + 1:]
                mid = s.split("/", 1)[0] if "/" in s else ""
                base = s.rsplit("/", 1)[-1] or s
                if mid and mid != base:
                    e["label"] = f"{e['label']} ({mid})"
                elif e.get("provider"):
                    e["label"] = f"{e['label']} ({e['provider']})"
        return {"models": out}

    def api_sync(self):
        seq = _sync_seq()
        result = {"version": _sync_version(seq, self._build_threads_payload), "seq": seq}
        if self.client_address[0] == "127.0.0.1":
            result["deviceAddress"] = _device_address
        return self.send_json(result)


    def api_usage_limits(self):
        return self.send_json(load_limits())

    def api_thread_live(self, tid):
        return self.send_json(_thread_live(tid))

    def api_search(self, q=None):
        qstr = ((q or {}).get("q") or [""])[0]
        return self.send_json(_search_threads(qstr))

    def api_usage(self, q=None):
        try:
            days = int(((q or {}).get("days") or ["0"])[0])
        except (TypeError, ValueError):
            days = 0
        if days not in (0, 1, 7, 30, 90):
            days = 0
        try:
            data = load_usage(days, wait_cold=False)
        except TimeoutError:
            # Cold build in flight: never 500 or freeze the tap. The
            # background scan fills the cache; the next open is fast.
            data = {"providers": [], "totals": {}, "updating": True,
                    "note": "Usage is updating - try again in a moment."}
        return self.send_json(data)

    def api_thread(self, tid, q):
        # Header from the projection DB (fast); the CLI `thread show`
        # spawn is only a fallback. Items come from one turn segment via
        # SQL range query, so opening a chat never parses its whole
        # history. `fresh=1` (plugin live-tail poll) is accepted and
        # ignored: the segment query is cheap and always current, and
        # cache-busting used to re-spawn the CLI on every poll.
        # `brief=1` (hill-climb R5): header + counts only, no items
        # segment scan. The plugin paints the header instantly and
        # fetches the full segment behind it. Measured default detail
        # on the heaviest thread: 257KB / 283ms; brief target <60ms.
        brief = (q.get("brief") or [""])[0] in ("1", "true")
        try:
            req_page = max(1, int((q.get("page") or ["999999"])[0]))
        except ValueError:
            req_page = 999999
        # Live baseline FIRST (before header and items snapshots):
        # events that land during this request then differ from the
        # baseline and trigger one more poll refresh instead of being
        # skipped, and liveVersion never trails the header it ships with.
        # One shared connection for the whole build: fresh connections
        # pay empty-page-cache first-touch per query (~2-4ms each).
        shared = _ro(3)
        live0 = _thread_live(tid, shared)
        th = _db_thread_header(tid, shared, live0.get("runStatus"))
        db_path = th is not None
        msgs = []
        if not th:
            data = cached(f"show:{tid}", 10, lambda: run_json(["thread", "show", tid, "--messages", "60", "--json"], timeout=90))
            th = data.get("thread") or {}
            msgs = data.get("messages") or []
        if brief:
            # Counts only: total items + segment count via the same
            # user-ordinal scan, no payload fetch/summarize.
            # SWR-cached 5s (hill-climb R6): counts move slowly; the
            # version string still carries live flow, so staleness
            # here costs at most one poll cycle of page-count drift.
            def _brief_counts():
                # Own connection per call (R19 QA): cached_swr may run
                # this on a background thread after the handler closed
                # `shared`; sqlite connections are same-thread only.
                _bc = _ro(3)
                try:
                    total_b = _bc.execute(
                        "SELECT COUNT(*) FROM orchestration_v2_projection_turn_items "
                        "WHERE thread_id=? AND type!='checkpoint'", (tid,)).fetchone()[0]
                    uords_b = _bc.execute(
                        "SELECT COUNT(*) FROM orchestration_v2_projection_turn_items "
                        "WHERE thread_id=? AND type='user_message' "
                        "AND COALESCE(json_extract(payload_json,'$.inputIntent'),'') "
                        "NOT IN ('steer','promoted_queued_to_steer')", (tid,)).fetchone()[0]
                    # R19 QA (DeepSeek thread 6): the detail path counts
                    # segments INCLUDING a possible leading segment
                    # (items before the first user message). Mirror it
                    # here or the brief paint shows a wrong page count
                    # for the ~0.5s until the full fetch lands.
                    first_ord_b = _bc.execute(
                        "SELECT MIN(ordinal) FROM orchestration_v2_projection_turn_items "
                        "WHERE thread_id=?", (tid,)).fetchone()[0]
                    first_user_ord_b = _bc.execute(
                        "SELECT MIN(ordinal) FROM orchestration_v2_projection_turn_items "
                        "WHERE thread_id=? AND type='user_message' "
                        "AND COALESCE(json_extract(payload_json,'$.inputIntent'),'') "
                        "NOT IN ('steer','promoted_queued_to_steer')", (tid,)).fetchone()[0]
                    pages_b = int(uords_b or 0)
                    if first_ord_b is not None and first_user_ord_b is not None \
                            and first_ord_b < first_user_ord_b:
                        has_lead_b = _bc.execute(
                            "SELECT 1 FROM orchestration_v2_projection_turn_items "
                            "WHERE thread_id=? AND ordinal<? AND type!='checkpoint' LIMIT 1",
                            (tid, first_user_ord_b)).fetchone()
                        if has_lead_b:
                            pages_b += 1
                    elif first_ord_b is not None and pages_b == 0:
                        pages_b = 1
                finally:
                    _bc.close()
                return int(total_b or 0), max(1, pages_b)
            try:
                items_total, pages = cached_swr(f"briefcounts:{tid}", 5, _brief_counts, max_stale=600)
            except Exception:
                items_total, pages = 0, 1
            items_chunk, pno, seg_truncated = [], pages, False
        else:
            items_chunk, pno, pages, items_total, seg_truncated = _thread_turn_items(tid, req_page, shared)
        if not items_chunk:
            per = 20
            msg_pages = max(1, (len(msgs) + per - 1) // per)
            pno_msg = min(req_page, msg_pages)
            chunk = msgs[(pno_msg - 1) * per: pno_msg * per]
            # Report CLI-message pagination, not the (empty) segment
            # pagination, or Older/Newer dead-end on fallback threads.
            pno, pages = pno_msg, msg_pages
        projects = load_projects()
        insts = load_settings_bits()["providerInstances"]
        pid = th.get("projectId") or ""
        proj = projects.get(pid, {})
        inst_id = th.get("providerInstanceId") or ""
        inst = insts.get(inst_id, {})
        now = datetime.now(timezone.utc)
        try:
            children, children_total = cached_swr(f"children:{tid}", 15,
                                                  lambda: _thread_children(tid), max_stale=600)
        except TimeoutError:
            # Children build stuck behind DB contention: serve stale
            # or empty rather than failing/hanging the whole detail.
            with cache_lock:
                _cent = cache.get(f"children:{tid}")
            if _cent and not isinstance(_cent[1], BaseException):
                children, children_total = _cent[1]
            else:
                children, children_total = [], 0
        act_text, act_kind = "", ""
        if db_path:
            act_text, act_kind = live0.get("activity") or "", live0.get("activityKind") or ""
        elif th.get("activeRunId") or th.get("waitingForInput") or (th.get("status") or "") == "running":
            act_text, act_kind = _live_activity(tid)
        bg_raw = th.get("pendingBackgroundTasks")
        bg_count = len(bg_raw) if isinstance(bg_raw, list) else _as_int(bg_raw)
        ctx0 = _thread_context(tid, shared)
        ms0 = th.get("modelSelection") if isinstance(th.get("modelSelection"), dict) else {}
        th_options = _selection_options(ms0.get("options", th.get("options")))
        pend_list = _pending_requests(tid, shared)
        pend_count = len(pend_list)
        # One resolved active-run id for both fields: the DB header's
        # activeRunId is always "", so "running" must use the fallback
        # too or Stop/live-expansion never engage on the DB path.
        active_id = th.get("activeRunId") or _latest_active_run(tid, shared)
        # live0's queuedCount counts the identical row set (audit B).
        queued_count0 = live0.get("queuedCount")
        if queued_count0 is None:
            queued_count0 = _queued_count(tid, shared)
        queued_runs0 = _queued_runs(tid, shared)
        shared.close()
        # Never block thread rendering on discovery. A cold catalog warms
        # behind the first request, and the picker can still fetch it.
        try:
            catalog = cached_swr("models", 120, self._build_models_payload,
                                 max_stale=3600, block_cold=False)
        except TimeoutError:
            catalog = {}
        selected = next((m for m in catalog.get("models", [])
                         if m["provider"] == inst_id and m["model"] == th.get("model")), {})
        effort = next((d for d in selected.get("optionDescriptors", [])
                       if d["id"] == selected.get("effortOption")), None)
        return self.send_json({
            "thread": {"threadId": tid, "group": _thread_group(th.get("group")), "title": th.get("title") or tid, "status": th.get("status") or "",
                       "model": th.get("model") or "",
                       "modelLabel": _model_pretty_name(th.get("model") or ""),
                       "providerInstanceId": inst_id,
                       "providerIcon": selected.get("icon") or inst.get("icon") or provider_icon(inst_id),
                       **({"effortDescriptor": effort} if effort else {}),
                       "providerLabel": inst.get("displayName") or inst_id or (th.get("model") or "").split("/")[0],
                       "projectId": pid,
                       "projectName": proj.get("name") or ("No project" if not pid else ""),
                       "projectInitials": proj.get("initials") or "",
                       "running": bool(active_id) or bool(live0.get("running")),
                       "queuedCount": queued_count0,
                       "queuedRuns": queued_runs0,
                       "activeRunId": active_id,
                       "contextTokens": ctx0.get("usedTokens") or 0,
                       "contextMaxTokens": ctx0.get("maxTokens") or 0,
                       "options": th_options,
                       "pendingBackgroundTasks": bg_count,
                       "runtimeMode": th.get("runtimeMode") or "",
                       "interactionMode": th.get("interactionMode") or "",
                       "pendingRequestCount": pend_count,
                       "waitingForInput": pend_count > 0,
                       "waitingOnTask": bool(live0.get("waitingOnTask")),
                       "liveVersion": live0.get("version") or "",
                       "autoSettle": bool(th.get("autoSettle")),
                       "archived": bool(live0.get("archived")),
                       "settled": bool(th.get("settled")),
                       "snoozed": bool(th.get("snoozed")),
                       "snoozedUntil": th.get("snoozedUntil") or "",
                       "pinned": bool(th.get("pinned")),
                       "updatedAt": th.get("updatedAt") or "",
                       "ageLabel": age_label(th.get("updatedAt"), now),
                       "itemCount": th.get("itemCount") or live0.get("itemCount") or 0,
                       "parentThreadId": th.get("parentThreadId") or "",
                       "childrenTotal": children_total,
                       "liveActivity": act_text, "liveActivityKind": act_kind},
            "children": children,
            "pendingRequests": pend_list,
            # The rich items already carry these texts; duplicating
            # them as messages doubles payload bytes against the
            # plugin's response-size cap on mega-threads.
            "messages": [] if items_chunk else [{"role": m.get("role") or "?", "text": m.get("text") or ""} for m in chunk],
            "items": items_chunk,
            "itemsTotal": items_total,
            "itemsTruncated": bool(seg_truncated),
            "page": pno, "pages": pages, "total": items_total})

    def list_page(self, q):
        threads = cached("list", 5, _thread_list_source)
        rows = []
        for t in threads:
            tid = t.get("threadId") or t.get("id") or ""
            badges = ""
            if (t.get("status") or "").lower() == "running":
                badges += " <span class='badge'>RUNNING</span>"
            if t.get("waitingForInput"):
                badges += " <span class='badge'>NEEDS INPUT</span>"
            rows.append(f"<a class='row' href='/{TOKEN}/t/{quote(str(tid))}'><b>{esc(t.get('title') or tid)}</b>{badges}"
                        f"<br><span class='small'>{esc(t.get('model') or '')} | {esc(t.get('status') or '')} | {esc((t.get('updatedAt') or '')[:16])}</span></a>")
        note = q.get("note", [""])[0]
        body = (f"<h1>Threads</h1>" + (f"<p><b>{esc(note)}</b></p>" if note else "")
                + "".join(rows) + f"<p class='small'>{len(threads)} threads. Tap one to open it.</p>")
        self.send_page("Threads", body)

    def thread_page(self, tid, q):
        # Separate key from the API fallback (different CLI args/TTL):
        # sharing "show:{tid}" let whichever ran first serve the other.
        data = cached(f"showhtml:{tid}", 5, lambda: run_json(["thread", "show", tid, "--json"], timeout=90))
        th = data.get("thread") or {}
        msgs = data.get("messages") or []
        try:
            pno = max(1, int((q.get("page") or ["999999"])[0]))
        except ValueError:
            pno = 999999
        per = 20
        pages = max(1, (len(msgs) + per - 1) // per)
        pno = min(pno, pages)
        chunk = msgs[(pno - 1) * per: pno * per]
        running = "RUNNING" if th.get("activeRunId") else "idle"
        pending = th.get("pendingRequestCount") or 0
        out = [f"<h1>{esc(th.get('title') or tid)}</h1>"]
        out.append(f"<p class='small'>{esc(th.get('status') or '')} | {running} | model: {esc(th.get('model') or '-')} | pending: {pending}</p>")
        if pending:
            out.append("<p><b>WAITING:</b> this thread has a pending question/approval. Use the Approvals buttons below (or on the Kindle); the message box below sends a normal message.</p>")
            for req in _pending_requests(tid):
                if req.get("kind") == "approval":
                    out.append(f"<p><b>Approval:</b> {esc((req.get('prompt') or '')[:300])}</p>"
                               f"<form method='post' action='/{TOKEN}/t/approval'>"
                               f"<input type='hidden' name='threadId' value='{esc(tid)}'>"
                               f"<input type='hidden' name='requestId' value='{esc(req.get('requestId') or '')}'>"
                               "<button type='submit' name='decision' value='accept'>Approve</button> "
                               "<button type='submit' name='decision' value='acceptAlways'>Allow always</button> "
                               "<button type='submit' name='decision' value='decline'>Deny</button></form>")
        note = q.get("note", [""])[0]
        if note:
            out.append(f"<p><b>{esc(note)}</b></p>")
        if th.get("parentThreadId"):
            out.append(f"<p class='small'>Subagent of: {esc(th.get('parentThreadId'))} ({esc(th.get('relationshipToParent') or '')})</p>")
        for m in chunk:
            role = str(m.get("role") or "?").upper()
            out.append(f"<div class='role'>{esc(role)}</div><pre>{esc(m.get('text') or '')}</pre>")
        if not chunk:
            out.append("<p>No messages on this page.</p>")
        nav = ""
        if pno > 1:
            nav += f"<a class='nav' href='/{TOKEN}/t/{quote(tid)}?page={pno-1}'>Newer messages</a>"
        if pno < pages:
            nav += f"<a class='nav' href='/{TOKEN}/t/{quote(tid)}?page={pno+1}'>Older messages</a>"
        out.append(nav)
        out.append(f"<a class='nav' href='/{TOKEN}/t/{quote(tid)}?page={pno}'>Reload this page</a>")
        out.append(f"<a class='nav' href='/{TOKEN}/'>Thread list</a>")
        out.append("<h2>Send a message</h2>"
                   f"<form method='post' action='/{TOKEN}/t/send'>"
                   f"<input type='hidden' name='threadId' value='{esc(tid)}'>"
                   "<textarea name='text' required></textarea><br>"
                   "<button type='submit'>Send</button></form>")
        out.append("<h2>Stop</h2>"
                   f"<form method='post' action='/{TOKEN}/t/stop'>"
                   f"<input type='hidden' name='threadId' value='{esc(tid)}'>"
                   "<button type='submit'>Stop running turn</button></form>")
        self.send_page(th.get("title") or "Thread", "".join(out))

class _CompanionServer(ThreadingHTTPServer):
    # Defaults (backlog 5, no socket timeout) let half-open polls pin
    # handler threads until the process looks dead while alive.
    daemon_threads = True
    request_queue_size = 64

    def get_request(self):
        conn, addr = super().get_request()
        try:
            conn.settimeout(30)
        except OSError:
            pass
        return conn, addr

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        sys.stderr.write(f"companion handler error {type(exc).__name__}\n")
        sys.stderr.flush()

def _prewarm():
    # Warm the expensive caches shortly after startup so the first
    # Kindle open does not pay cold-DB scans (list build, usage).
    try:
        time.sleep(1)
        _sync_seq()
        load_settings_bits()
        load_projects()
        load_thread_providers()
        # Warm the two payloads the Kindle asks for first BEFORE the
        # heavier usage scan: previously usage blocked this one prewarm
        # thread and the first sidebar/models open after a restart paid
        # the full build while the user watched.
        h = object.__new__(H)
        cached("threads", 4, h._build_threads_payload)
        cached("models", 30, h._build_models_payload)
        _search_threads("", warm=True)
        try:
            load_limits()
        except Exception:
            pass
        load_usage(30)
    except Exception:
        pass

def _raise_priority():
    # The Task Scheduler default is BelowNormal (priority 7). On a busy PC
    # that starved the whole server: the same SQLite work took 10-25x
    # longer in-process than in a standalone Python run (measured
    # 2026-12-16: list build 5.3s vs 0.45s, providers 4.2s vs 0.18s).
    # AboveNormal keeps the interactive companion responsive without
    # letting background rebuilds outrank the user's apps.
    if sys.platform.startswith("win"):
        try:
            import ctypes
            from ctypes import wintypes
            k32 = ctypes.windll.kernel32
            # 64-bit process handles must not be truncated to c_int:
            # GetCurrentProcess returns the -1 pseudo-handle as a full
            # pointer, else SetPriorityClass fails with ERROR_INVALID_HANDLE.
            k32.GetCurrentProcess.restype = wintypes.HANDLE
            k32.GetCurrentThread.restype = wintypes.HANDLE
            k32.SetPriorityClass.argtypes = [wintypes.HANDLE, wintypes.DWORD]
            k32.SetPriorityClass.restype = wintypes.BOOL
            ok_p = k32.SetPriorityClass(k32.GetCurrentProcess(), 0x8000)
            # Task Scheduler starts tasks BelowNormal, and threads created
            # then keep LOW I/O + memory priority even after the CPU
            # class is raised (I/O priority is fixed at thread creation).
            # On a busy disk that starved every SQLite read: warm-up took
            # 25s under the task vs 2.4s when started at Normal (measured
            # 2026-12-16). Raise I/O priority to Normal now; threads and
            # child processes (the t3 CLI) created later inherit it.
            cur_t = k32.GetCurrentThread()
            io_status = None
            try:
                ntdll = ctypes.WinDLL("ntdll")
                ntdll.NtSetInformationThread.argtypes = [
                    wintypes.HANDLE, ctypes.c_ulong, ctypes.c_void_p, ctypes.c_ulong]
                ntdll.NtSetInformationThread.restype = ctypes.c_long
                io_val = ctypes.c_ulong(2)  # IoPriorityNormal
                io_status = ntdll.NtSetInformationThread(
                    cur_t, 22, ctypes.byref(io_val), 4)  # ThreadIoPriority
            except Exception as e_io:
                io_status = "err:" + str(e_io)[:40]
            mem_ok = None
            try:
                k32.SetThreadInformation.argtypes = [
                    wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
                k32.SetThreadInformation.restype = wintypes.BOOL
                mem = ctypes.c_ulong(5)  # MEMORY_PRIORITY_NORMAL
                mem_ok = bool(k32.SetThreadInformation(cur_t, 0, ctypes.byref(mem), 4))
            except Exception as e_mem:
                mem_ok = "err:" + str(e_mem)[:40]
            sys.stderr.write("priority raise: class_ok=%s io_status=%s mem_ok=%s\n"
                             % (ok_p, io_status, mem_ok))
            sys.stderr.flush()
        except Exception as e:
            sys.stderr.write("priority raise error: %s\n" % e)
    else:
        try:
            os.nice(-5)
        except Exception:
            pass

if __name__ == "__main__":
    import faulthandler
    faulthandler.enable()
    _raise_priority()
    srv = _CompanionServer(("127.0.0.1", PORT), H)
    # Never listen on every adapter. Retry the selected IP after boot or VPN reconnect.
    def serve_device():
        global _device_address
        while True:
            try:
                with open(os.path.join(BASE, "listen-ip.txt"), encoding="ascii") as f:
                    address = ipaddress.IPv4Address(f.read().strip())
                if not any(address in ipaddress.ip_network(network) for network in
                           ("100.64.0.0/10", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
                    return
                with _CompanionServer((str(address), PORT), H) as device:
                    _device_address = str(address)
                    try:
                        device.serve_forever()
                    finally:
                        _device_address = None
            except (OSError, ValueError):
                time.sleep(10)
    threading.Thread(target=serve_device, daemon=True).start()
    print(f"Kindle Companion on port {PORT}, token in token.txt", flush=True)
    threading.Thread(target=_prewarm, daemon=True).start()
    srv.serve_forever()
